# zig-kernel-ioctl

Módulo do kernel Linux (`zigcalc.ko`) com uma calculadora de inteiros de 32 bits escrita em **Zig 0.16.0**. O módulo cria o dispositivo de caractere `/dev/zigcalc`, e o programa `zigcalc` (também em Zig) faz as requisições pela chamada de sistema já existente `ioctl(2)`. Nenhuma syscall nova foi criada.

Trabalho de Sistemas Operacionais. Grupo: Aline Douaki, Guilherme Biribilli e Mateus Borba.

```
 zigcalc (espaço de usuário)            kernel Linux
 ──────────────────────────             ────────────────────────────────────────────
 openat("/dev/zigcalc")  ──────────▶    chrdev_open → cdev → zigcalc_fops
 ioctl(fd, ZIGCALC_SOMA, &req) ────▶    vfs_ioctl → .unlocked_ioctl = zigcalc_ioctl (C)
                                           zig_comando_valido(cmd)     (Zig)
                                           copy_from_user(&req, arg)   (C)
                                           zig_executar(cmd, &req)     (Zig: valida, calcula, errno)
                                           copy_to_user(arg, &req)     (C)
 Resultado: 30           ◀──────────    retorno 0 ou -ENOTTY/-EFAULT/-EDOM/-ERANGE
 close(fd)
```

## Estrutura

| Caminho | Conteúdo |
|---|---|
| `kernel/zigcalc.zig` | Lógica do módulo em Zig: identificação do comando, operações com verificação de transbordamento, mapeamento de erros para errno, testes unitários |
| `kernel/zigcalc_abi.zig` | Contrato binário em Zig (struct e números `_IOWR`), compartilhado com o cliente |
| `kernel/zigcalc_glue.c` | Camada mínima em C: registro do dispositivo, `file_operations`, `copy_from_user`/`copy_to_user` |
| `kernel/zigcalc_ioctl.h` | Contrato binário em C (`struct zigcalc_req`, `ZIGCALC_SOMA` ...) |
| `kernel/Kbuild` | Build do módulo: compila o Zig com flags de kernel e linka com o C em `zigcalc.ko` |
| `client/main.zig` | Cliente `zigcalc` (só interface com o usuário e comunicação com o dispositivo) |
| `tests/test.sh` | Bateria de testes obrigatórios, gera evidências em `docs/evidencias/` |
| `tests/sonda.zig` | Ferramenta de teste que envia requisições inválidas e faz carga concorrente |
| `build.zig` | Build do cliente, da sonda e dos testes unitários |
| `Makefile` | Atalhos para tudo acima |
| `docs/relatorio.pdf` | Relatório técnico |
| `docs/relatorio.md`, `docs/relatorio.css` | Fonte do relatório |
| `docs/prints/`, `docs/evidencias/` | Prints e saídas reais dos testes (índice no Apêndice A do relatório) |

O PDF é gerado a partir do Markdown: `pandoc relatorio.md -s --toc --toc-depth=2 --embed-resources --css relatorio.css -o relatorio.html` (em `docs/`), e depois o HTML é impresso em PDF pelo navegador (A4, sem cabeçalho e rodapé). No Alpine, o pandoc vem do pacote `pandoc-cli`.

## Contrato da interface

```c
struct zigcalc_req { int32_t a; int32_t b; int32_t resultado; };   /* 12 bytes */

#define ZIGCALC_SOMA _IOWR('z', 1, struct zigcalc_req)
#define ZIGCALC_SUB  _IOWR('z', 2, struct zigcalc_req)
#define ZIGCALC_MULT _IOWR('z', 3, struct zigcalc_req)
#define ZIGCALC_DIV  _IOWR('z', 4, struct zigcalc_req)
```

| Situação | Retorno do ioctl |
|---|---|
| Operação válida | `0` e `resultado` preenchido |
| Comando desconhecido (nr, tipo ou tamanho diferente) | `-ENOTTY` |
| Ponteiro de usuário inválido | `-EFAULT` |
| Divisão por zero | `-EDOM` |
| Transbordamento (inclui `INT32_MIN / -1`) | `-ERANGE` |

A divisão devolve o quociente truncado em direção a zero, como o `/` do C (`-7 / 2 = -3`).

## 1. Preparar o ambiente (VM Alpine Linux)

> Teste módulos do kernel **apenas em uma VM descartável**. Crie um snapshot antes do primeiro `insmod`.

```sh
# Ferramentas
apk add build-base make kmod strace git

# Headers do kernel que está rodando. O sufixo de `uname -r` diz a variante:
uname -r                 # ex.: 6.18.64-0-virt -> linux-virt-dev ; ...-lts -> linux-lts-dev
apk add linux-virt-dev   # ou linux-lts-dev
ls /lib/modules/$(uname -r)/build   # precisa existir

# Zig 0.16.0 (repositório community do Alpine 3.24)
apk add zig
zig version              # 0.16.0
```

Se `/lib/modules/$(uname -r)/build` não existir, o pacote `-dev` é de outra versão do kernel. Foi o que aconteceu na nossa VM: o kernel era o 6.18.60 e o repositório só tinha headers do 6.18.64. A solução é atualizar o kernel para a mesma versão e reiniciar (`apk add -u linux-virt && reboot`), porque o módulo precisa ser compilado para o kernel em execução: mesma configuração no vermagic e mesmos CRCs dos símbolos usados (modversions). Ver `docs/evidencias/01-ambiente.txt`.

Se o pacote `zig` não estiver disponível, use o binário oficial (estático, funciona com musl): `https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz`.

## 2. Compilar o módulo

```sh
make modulo      # gera kernel/zigcalc.ko e copia para ./zigcalc.ko
make info        # modinfo ./zigcalc.ko
```

Por baixo, `make -C /lib/modules/$(uname -r)/build M=$PWD/kernel modules` lê `kernel/Kbuild`. O `zigcalc_glue.c` é compilado pelo gcc com as flags do kernel, e o `zigcalc.zig` passa por três passos:

```
  CC [M]  zigcalc_glue.o
  ZIG     zigcalc_zig.s          # zig build-obj ... -femit-asm (código gerado pelo Zig)
  RETHUNK zigcalc_zig_rethunk.s  # cada `ret` vira `jmp __x86_return_thunk`
  AS      zigcalc_zig.o          # zig cc -c, e confere que não há nenhum ud2 no objeto
  LD [M]  zigcalc.o              # ld -r: C + Zig
  MODPOST Module.symvers
  CC [M]  zigcalc.mod.o
  CC [M]  .module-common.o
  LD [M]  zigcalc.ko
```

O build falha de propósito em dois casos. O primeiro é se o assembly do Zig não tiver nenhum `ret` para trocar, ou se sobrar algum depois da troca. O segundo é se o objeto Zig tiver alguma instrução `ud2`: ela seria um caminho de `@trap`/panic, e dentro do kernel isso é um Oops. Ver `docs/evidencias/02b-travas-do-build.txt`.

As flags do Zig são:

```sh
zig build-obj -target x86_64-freestanding-none \
  -mcpu=x86_64-mmx-sse-sse2-avx-avx2+soft_float+retpoline+retpoline_external_thunk \
  -mcmodel=kernel -mno-red-zone -O ReleaseSmall -fno-PIC \
  -fno-stack-check -fno-stack-protector -fno-unwind-tables -fno-builtin -fno-strip \
  -fno-emit-bin -femit-asm=zigcalc_zig.s zigcalc.zig
```

O `kernel/Kbuild` comenta o motivo de cada uma.

O passo RETHUNK existe porque o kernel do Alpine usa `CONFIG_MITIGATION_RETHUNK=y` (mitigação de Retbleed/SRSO). Todo `ret` do kernel precisa ser `jmp __x86_return_thunk`, para o kernel ajustar esses pontos na carga do módulo (seção `.return_sites`). O gcc faz isso com `-mfunction-return=thunk-extern`, mas o Zig 0.16.0 não tem opção equivalente. Por isso o Kbuild pede ao Zig o assembly e reescreve só a instrução de retorno. Sem esse passo, o objtool avisa `'naked' return found in MITIGATION_RETHUNK build`. Em kernels sem essa opção, o objeto sai direto do Zig.

As falhas de integração que encontramos e as correções estão em `docs/evidencias/02a-build-falhas-e-correcoes.txt`.

## 3. Compilar o cliente

```sh
make cliente     # gera ./zigcalc e ./zigcalc-sonda
make unit        # testes das operações Zig fora do kernel (zig build test)
```

## 4. Carregar o módulo

```sh
insmod ./zigcalc.ko
lsmod | grep zigcalc
ls -l /dev/zigcalc
dmesg | tail -n 30
```

O módulo pede um major livre (`alloc_chrdev_region`), registra o `cdev` e cria a classe e o device (`class_create`/`device_create`). O major alocado aparece em `/proc/devices`, em `/sys/class/zigcalc/zigcalc/dev` e no `dmesg`.

Como o nó aparece no Alpine:
1. O `device_create` gera um uevent.
2. O **devtmpfs** cria `/dev/zigcalc` com o modo `0666`, pedido pelo callback `devnode` do módulo.
3. O kernel chama o hotplug (`/proc/sys/kernel/hotplug` = `/sbin/mdev`).
4. O **mdev** do busybox aplica o `/etc/mdev.conf`. Sem regra para `zigcalc`, ele usa o padrão `root:root 0660`.

Para o cliente funcionar sem root, como no exemplo do enunciado, acrescente esta regra ao `/etc/mdev.conf`, **antes** da linha `$MODALIAS` (o mdev usa a primeira regra que casar):

```
zigcalc	root:root 0666
```

Depois recarregue o módulo (`rmmod zigcalc; insmod ./zigcalc.ko`). O `tests/test.sh` confere essa regra: se ela existir, testa o modo 0666 e roda o cliente como `nobody`; se faltar, mostra um aviso com a linha acima. Ver `docs/evidencias/05-investigacao-dev-mdev.txt` e `05b-regra-mdev.txt`.

## 5. Usar e testar

```sh
$ ./zigcalc soma 10 20
Resultado: 30
$ ./zigcalc div 10 0
Erro: divisão por zero

strace -e trace=openat,ioctl,close ./zigcalc soma 10 20
```

Bateria completa (como root; carrega, testa e descarrega o módulo):

```sh
make test        # ou: sh tests/test.sh
```

O script cobre os testes da seção 8 do enunciado:
- carga do módulo, `lsmod` e `/dev/zigcalc`
- as quatro operações
- divisão por zero, comando desconhecido e transbordamento
- ponteiro inválido
- 50 processos simultâneos e 16 threads no mesmo descritor
- `strace`, `rmmod` e `dmesg`

A saída, o `modinfo`, o `strace` e o `dmesg` de cada execução ficam em `docs/evidencias/teste-<data-hora>/`.

## 6. Descarregar o módulo

```sh
rmmod zigcalc
ls /dev/zigcalc  # não deve existir mais
dmesg | tail -n 5
```

## Limpeza

```sh
make clean
```
