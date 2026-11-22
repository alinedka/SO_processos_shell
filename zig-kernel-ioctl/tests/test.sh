#!/bin/sh
# tests/test.sh — bateria de testes obrigatórios do zigcalc (seção 8 do enunciado).
#
# Uso (como root, na VM Alpine, depois de `make`):
#     sh tests/test.sh
#
# Cada execução grava as evidências em docs/evidencias/teste-<data-hora>/:
#     saida.txt    tudo o que aparece no terminal
#     modinfo.txt  saída do modinfo
#     strace.txt   chamadas openat/ioctl/close do cliente
#     dmesg.txt    mensagens do kernel geradas durante o teste
#
# Código de saída: 0 se todos os testes passaram, 1 se algum falhou.

set -u

DIR=$(cd "$(dirname "$0")/.." && pwd)
KO="$DIR/zigcalc.ko"
CLI="$DIR/zigcalc"
SONDA="$DIR/zigcalc-sonda"
DEV=/dev/zigcalc

CARIMBO=$(date +%Y%m%d-%H%M%S)
EVID="$DIR/docs/evidencias/teste-$CARIMBO"
mkdir -p "$EVID"
SAIDA="$EVID/saida.txt"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASSOU=0
FALHOU=0

log()   { printf '%s\n' "$*" | tee -a "$SAIDA"; }
ok()    { PASSOU=$((PASSOU + 1)); log "  [OK]    $*"; }
falha() { FALHOU=$((FALHOU + 1)); log "  [FALHA] $*"; }
secao() { log ""; log "== $* =="; }

# executa "descrição" "saída esperada (trecho)" "código esperado" comando...
# Confere o trecho na saída combinada (stdout+stderr) e o código de saída.
confere() {
	desc=$1; esperado=$2; cod_esperado=$3; shift 3
	saida=$("$@" 2>&1); cod=$?
	log "  \$ $(echo "$@" | sed "s|$DIR/||g")"
	printf '%s\n' "$saida" | sed 's/^/    /' | tee -a "$SAIDA"
	if [ "$cod" -eq "$cod_esperado" ] && printf '%s' "$saida" | grep -qF -- "$esperado"; then
		ok "$desc"
	else
		falha "$desc (esperado '$esperado' com código $cod_esperado; obtido código $cod)"
	fi
}

# ---------------------------------------------------------------------------
secao "Ambiente"
if [ "$(id -u)" -ne 0 ]; then
	echo "Este script precisa de root (insmod/rmmod/dmesg). Rode: su -c 'sh tests/test.sh'" >&2
	exit 1
fi
for f in "$KO" "$CLI" "$SONDA"; do
	if [ ! -f "$f" ]; then
		echo "Arquivo ausente: $f — rode 'make' antes." >&2
		exit 1
	fi
done
log "  data:    $(date)"
log "  kernel:  $(uname -r) ($(uname -m))"
log "  zig:     $(zig version 2>/dev/null || echo 'não encontrado no PATH')"
log "  módulo:  vermagic $(modinfo -F vermagic "$KO")"

# Garante estado limpo.
if lsmod | grep -qw '^zigcalc'; then
	log "  módulo já carregado; removendo antes de começar"
	rmmod zigcalc
fi

# Marca no log do kernel, para separar o dmesg desta execução.
MARCA="zigcalc-teste-$CARIMBO"
echo "$MARCA inicio" > /dev/kmsg

# ---------------------------------------------------------------------------
secao "1. Carregamento do módulo (insmod)"
if insmod "$KO" 2>>"$SAIDA"; then ok "insmod ./zigcalc.ko"; else falha "insmod ./zigcalc.ko"; fi

secao "2. Consulta com lsmod"
linha=$(lsmod | grep -w '^zigcalc')
log "    $linha"
if [ -n "$linha" ]; then ok "zigcalc aparece no lsmod"; else falha "zigcalc não aparece no lsmod"; fi

modinfo "$KO" > "$EVID/modinfo.txt" 2>&1
sed 's/^/    /' "$EVID/modinfo.txt" | tee -a "$SAIDA"

secao "3. Verificação de /dev/zigcalc"
# O nó é criado de forma assíncrona pelo devtmpfs/mdev; espera até 3 s.
i=0
while [ ! -c "$DEV" ] && [ $i -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
if [ -c "$DEV" ]; then
	log "    $(ls -l "$DEV")"
	log "    $(grep zigcalc /proc/devices) (em /proc/devices: major nome)"
	ok "$DEV existe e é dispositivo de caractere"
else
	falha "$DEV não foi criado"
fi

# Permissão do nó. O módulo pede 0666 (callback devnode), mas no Alpine o mdev
# reaplica o /etc/mdev.conf; sem uma regra para zigcalc, o padrão é root:root 0660.
secao "3b. Permissão de /dev/zigcalc (mdev)"
if [ -f /etc/mdev.conf ] && ! grep -qE '^[[:space:]]*zigcalc[[:space:]]' /etc/mdev.conf; then
	log "  [AVISO] /etc/mdev.conf não tem regra para zigcalc: o nó fica root:root 0660"
	log "          e só o root consegue usar o cliente. Para liberar usuários comuns,"
	log "          adicione antes da linha \$MODALIAS:   zigcalc root:root 0666"
else
	if [ -f /etc/mdev.conf ]; then
		log "    regra no mdev.conf: $(grep -E '^[[:space:]]*zigcalc[[:space:]]' /etc/mdev.conf)"
	fi
	modo=$(stat -c %a "$DEV" 2>/dev/null)
	if [ "$modo" = "666" ]; then ok "$DEV com modo 0666"; else falha "$DEV com modo $modo (esperado 666)"; fi
	confere "cliente como usuário comum (nobody), sem root" "Resultado: 5" 0 \
		su -s /bin/sh nobody -c "$CLI soma 2 3"
fi

# ---------------------------------------------------------------------------
secao "4. Operações"
confere "soma 10 20"          "Resultado: 30"  0 "$CLI" soma 10 20
confere "sub 50 15"           "Resultado: 35"  0 "$CLI" sub 50 15
confere "mult 7 8"            "Resultado: 56"  0 "$CLI" mult 7 8
confere "div 100 4"           "Resultado: 25"  0 "$CLI" div 100 4
confere "soma com negativos"  "Resultado: -10" 0 "$CLI" soma -30 20
confere "mult com negativos"  "Resultado: 12"  0 "$CLI" mult -3 -4
confere "div trunca p/ zero"  "Resultado: -3"  0 "$CLI" div -7 2
confere "limite máximo"       "Resultado: 2147483647"  0 "$CLI" soma 2147483646 1
confere "limite mínimo"       "Resultado: -2147483648" 0 "$CLI" sub -2147483647 1

secao "5. Divisão por zero (-EDOM)"
confere "div 10 0"  "Erro: divisão por zero" 1 "$CLI" div 10 0
confere "div 0 0"   "Erro: divisão por zero" 1 "$CLI" div 0 0

secao "6. Comando desconhecido (-ENOTTY)"
confere "nr de comando inexistente"     "OK: cmd-invalido"   0 "$SONDA" cmd-invalido
confere "tamanho de struct diferente"   "OK: tamanho-errado" 0 "$SONDA" tamanho-errado
confere "número mágico diferente"       "OK: tipo-errado"    0 "$SONDA" tipo-errado

secao "7. Transbordamento aritmético (-ERANGE)"
confere "soma INT_MAX + 1"   "transbordamento" 1 "$CLI" soma 2147483647 1
confere "soma INT_MIN + -1"  "transbordamento" 1 "$CLI" soma -2147483648 -1
confere "sub INT_MIN - 1"    "transbordamento" 1 "$CLI" sub -2147483648 1
confere "mult 65536 * 65536" "transbordamento" 1 "$CLI" mult 65536 65536
confere "div INT_MIN / -1"   "transbordamento" 1 "$CLI" div -2147483648 -1

secao "8. Ponteiro de usuário inválido (-EFAULT)"
confere "arg = NULL"              "OK: ponteiro-nulo"   0 "$SONDA" ponteiro-nulo
confere "arg = endereço do kernel" "OK: ponteiro-kernel" 0 "$SONDA" ponteiro-kernel

# ---------------------------------------------------------------------------
secao "9. Execução simultânea de clientes"
# 9a. 50 processos zigcalc ao mesmo tempo, cada um com operandos diferentes.
N=50
i=1
while [ $i -le $N ]; do
	"$CLI" mult "$i" 1000 > "$TMP/c$i" 2>&1 &
	i=$((i + 1))
done
wait
erros=0
i=1
while [ $i -le $N ]; do
	if ! grep -qx "Resultado: $((i * 1000))" "$TMP/c$i"; then
		erros=$((erros + 1))
		log "    processo $i: $(cat "$TMP/c$i")"
	fi
	i=$((i + 1))
done
if [ $erros -eq 0 ]; then ok "$N processos simultâneos, todos corretos"; else falha "$erros de $N processos com resultado errado"; fi

# 9b. Várias threads fazendo ioctl no MESMO descritor.
confere "16 threads x 20000 ioctls no mesmo fd" "OK: concorrente" 0 "$SONDA" concorrente 16 20000

# ---------------------------------------------------------------------------
secao "10. strace do cliente"
if command -v strace >/dev/null 2>&1; then
	strace -e trace=openat,ioctl,close -o "$EVID/strace.txt" "$CLI" soma 10 20 >/dev/null 2>&1
	grep -E 'zigcalc|ioctl' "$EVID/strace.txt" | sed 's/^/    /' | tee -a "$SAIDA"
	if grep -q 'openat(.*"/dev/zigcalc"' "$EVID/strace.txt" && grep -q 'ioctl(' "$EVID/strace.txt"; then
		ok "strace mostra openat em /dev/zigcalc e ioctl"
	else
		falha "strace não mostrou openat/ioctl esperados"
	fi
else
	falha "strace não instalado (apk add strace)"
fi

# ---------------------------------------------------------------------------
secao "11. Descarregamento do módulo (rmmod)"
if rmmod zigcalc 2>>"$SAIDA"; then ok "rmmod zigcalc"; else falha "rmmod zigcalc"; fi
if lsmod | grep -qw '^zigcalc'; then falha "módulo ainda listado no lsmod"; else ok "módulo saiu do lsmod"; fi
i=0
while [ -e "$DEV" ] && [ $i -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
if [ -e "$DEV" ]; then falha "$DEV continua existindo"; else ok "$DEV removido"; fi
if grep -q zigcalc /proc/devices; then falha "major ainda registrado em /proc/devices"; else ok "major liberado em /proc/devices"; fi
confere "cliente sem módulo carregado" "não existe" 3 "$CLI" soma 1 2

# ---------------------------------------------------------------------------
secao "12. Verificação do dmesg"
dmesg | sed -n "/$MARCA inicio/,\$p" > "$EVID/dmesg.txt"
sed 's/^/    /' "$EVID/dmesg.txt" | tail -n 40 | tee -a "$SAIDA"
if grep -qE 'BUG:|Oops|WARNING:|general protection|Call Trace|kernel panic|segfault|unable to handle' "$EVID/dmesg.txt"; then
	falha "dmesg contém falhas do kernel (ver $EVID/dmesg.txt)"
else
	ok "dmesg sem BUG/Oops/WARNING/Call Trace"
fi
if grep -q 'zigcalc: carregado' "$EVID/dmesg.txt" && grep -q 'zigcalc: descarregado' "$EVID/dmesg.txt"; then
	ok "dmesg registra carga e descarga"
else
	falha "dmesg não registra carga e descarga"
fi

# ---------------------------------------------------------------------------
secao "Resumo"
log "  passaram: $PASSOU"
log "  falharam: $FALHOU"
log "  evidências: $EVID"
[ "$FALHOU" -eq 0 ]
