---
title: "zig-kernel-ioctl: uma calculadora em Zig dentro do kernel Linux, acessada por ioctl(2)"
subtitle: "Relatório técnico, Sistemas Operacionais"
author: "Aline Douaki, Guilherme Biribilli e Mateus Borba"
date: "Novembro de 2026"
lang: pt-BR
---

**Repositório:** `https://github.com/ledros0/MBR.exe`, branch `zig-kernel-ioctl`, pasta `zig-kernel-ioctl/`.
**Ambiente dos testes:** VM Alpine Linux 3.24.3, kernel `6.18.64-0-virt` (x86_64), Zig 0.16.0, gcc 15.2.0.
**Referências ao kernel:** todas as citações de código-fonte do Linux usam a árvore *stable* na tag `v6.18.64`, a mesma versão do kernel em execução. Elas aparecem no formato `arquivo:linha`.

# 1. Introdução

Um processo comum não pode executar código do kernel diretamente. O único caminho é uma **chamada de sistema**. Criar uma syscall nova exigiria alterar a tabela de chamadas e recompilar o kernel. Este trabalho mostra que isso não é necessário: com um **módulo carregável** e a syscall já existente `ioctl(2)`, é possível oferecer uma funcionalidade nova aos processos.

O projeto implementa o módulo `zigcalc.ko`, que:

* registra o **dispositivo de caractere** `/dev/zigcalc`;
* recebe requisições pelo campo `.unlocked_ioctl` da `struct file_operations`;
* executa as quatro operações (soma, subtração, multiplicação e divisão de inteiros de 32 bits com sinal) em **código Zig 0.16.0 ligado dentro do próprio `.ko`**;
* devolve o resultado ou um código de erro (`-ENOTTY`, `-EFAULT`, `-EDOM`, `-ERANGE`).

O programa `zigcalc`, também em Zig, só interpreta a linha de comando, abre o dispositivo, chama `ioctl` e mostra a resposta. Ele não faz nenhum cálculo.

## 1.1 Arquitetura adotada

```
 ESPAÇO DE USUÁRIO                      KERNEL LINUX
 ─────────────────                      ──────────────────────────────────────────────
 zigcalc soma 10 20
   openat("/dev/zigcalc") ──syscall──▶  do_sys_openat2 → do_dentry_open → chrdev_open
                                          → kobj_lookup(cdev_map, 245:0) → zigcalc_fops
   ioctl(3, ZIGCALC_SOMA, &req) ──────▶ entry_SYSCALL_64 → do_syscall_64 → sys_ioctl
                                          → vfs_ioctl → f_op->unlocked_ioctl
                                          ┌──────────── zigcalc_glue.c (C) ────────────┐
                                          │ zigcalc_ioctl():                           │
                                          │   zig_comando_valido(cmd)      ──▶ Zig     │
                                          │   copy_from_user(&req, arg, 12)            │
                                          │   zig_executar(cmd, &req)      ──▶ Zig     │
                                          │   copy_to_user(arg, &req, 12)              │
                                          └────────────────────────────────────────────┘
   "Resultado: 30"   ◀───── retorno 0 ou -ENOTTY / -EFAULT / -EDOM / -ERANGE
   close(3)
```

A divisão de responsabilidades foi deliberada:

* **Zig** (`kernel/zigcalc.zig`): identifica o comando, valida os operandos, calcula com verificação de transbordamento e traduz cada erro para um `errno`.
* **C** (`kernel/zigcalc_glue.c`): faz só o que exige as interfaces C do kernel. Isso inclui registrar o dispositivo, preencher a `file_operations` e copiar dados entre os espaços de endereçamento.

# 2. Fundamentação técnica

## 2.1 Espaço de usuário e espaço de kernel

O processador x86_64 executa em níveis de privilégio. O kernel roda em **ring 0** e os processos em **ring 3**. Em ring 3, instruções privilegiadas (acesso a portas de E/S, troca de tabela de páginas, desabilitar interrupções) geram exceção. Além disso, as páginas do kernel são marcadas como *supervisor* nas tabelas de páginas e não podem ser acessadas pelo processo. No x86_64, o espaço virtual é dividido ao meio: a metade inferior (até `USER_PTR_MAX`) é do processo, e a superior (endereços `0xffff8...`) é do kernel. Cada processo tem o seu espaço de usuário, mas todos compartilham o mesmo kernel.

## 2.2 Chamadas de sistema

Uma syscall é a porta de entrada controlada para o ring 0. No x86_64, o processo coloca o número da chamada em `rax` (por exemplo, 16 para `ioctl`, ver `arch/x86/entry/syscalls/syscall_64.tbl:28`) e os argumentos em `rdi`, `rsi`, `rdx`... e então executa a instrução `syscall`. O processador muda para ring 0 e salta para o endereço configurado pelo kernel no MSR `LSTAR`, que é `entry_SYSCALL_64` (`arch/x86/entry/entry_64.S:87`). Esse código troca o `gs` (`swapgs`, linha 91), troca para a tabela de páginas do kernel quando o PTI está ativo (`SWITCH_TO_KERNEL_CR3`, linha 94; ver questão 1) e chama `do_syscall_64` (linha 121, em `arch/x86/entry/syscall_64.c:87`). Essa função despacha por `x64_sys_call()` (linha 35) para a implementação, no nosso caso `SYSCALL_DEFINE3(ioctl, ...)`. A volta para ring 3 normalmente é feita por `sysretq` (`entry_64.S:166`). Quando o estado dos registradores não permite isso com segurança, `do_syscall_64` devolve `false` (`syscall_64.c:86`), e a volta é feita por `iretq` (`entry_64.S:130` e `:659`).

## 2.3 Módulos carregáveis

Um **módulo** (`.ko`) é um objeto ELF relocável que o kernel carrega em tempo de execução, com `insmod` (syscall `finit_module`, `kernel/module/main.c:3751`). O kernel aloca memória para as seções, resolve os símbolos indefinidos contra os símbolos exportados (`EXPORT_SYMBOL`), aplica as relocações e chama a função de inicialização. A partir daí, o código do módulo roda em ring 0, com os mesmos privilégios do resto do kernel.

## 2.4 Dispositivos de caractere

Um dispositivo de caractere é identificado por um par **major:minor** (`dev_t`). O kernel mantém um mapa de `dev_t` para `struct cdev` (`cdev_map`, em `fs/char_dev.c`), e cada `cdev` aponta para uma `struct file_operations`. O arquivo `/dev/zigcalc` é só um inode especial que guarda o `dev_t`. Ao abrir esse arquivo, o kernel usa o `dev_t` para encontrar o `cdev` e passa a usar as operações do driver.

## 2.5 ioctl(2)

`read` e `write` transferem bytes. Já `ioctl(fd, cmd, arg)` é um canal genérico de controle: o significado de `cmd` e `arg` é definido pelo driver. Por convenção, `cmd` é montado com as macros de `include/uapi/asm-generic/ioctl.h`:

| Bits | Campo | No `ZIGCALC_SOMA` |
|----------|--------------------------------------|------------------------|
| 0–7 | `nr` (número do comando) | `0x01` |
| 8–15 | `type` (número "mágico") | `0x7a` (`'z'`) |
| 16–29 | `size` (`sizeof` do argumento) | `0x00c` (12 bytes) |
| 30–31 | `dir` (`_IOC_READ`\|`_IOC_WRITE`) | `3` |

`_IOWR('z', 1, struct zigcalc_req)` gera `0xC00C7A01` (`ioctl.h:88`, com `_IOC_WRITE = 1` e `_IOC_READ = 2`, linhas 62 e 66). O `strace` decodifica exatamente esses campos (seção 4.3).

# 3. Implementação

## 3.1 Estrutura do projeto

| Arquivo | Linguagem | Responsabilidade |
|------------------------|----------|----------------------------------------------------|
| `kernel/zigcalc.zig` | Zig | Operações, identificação do comando, validação, transbordamento, tradução para `errno`, testes unitários |
| `kernel/zigcalc_abi.zig` | Zig | Contrato binário (struct e números de comando), compartilhado com o cliente |
| `kernel/zigcalc_glue.c` | C | Registro do dispositivo, `file_operations`, `copy_from_user`/`copy_to_user`, init/exit |
| `kernel/zigcalc_ioctl.h` | C | O mesmo contrato binário, do lado C |
| `kernel/Kbuild` | make | Compila o Zig com flags de kernel e liga com o C em `zigcalc.ko` |
| `client/main.zig` | Zig | Cliente `zigcalc` |
| `tests/sonda.zig` | Zig | Ferramenta de teste: requisições inválidas e carga concorrente |
| `tests/test.sh` | sh | Bateria dos testes obrigatórios |

## 3.2 Contrato binário

```c
struct zigcalc_req { int32_t a; int32_t b; int32_t resultado; };      /* 12 bytes */
#define ZIGCALC_SOMA _IOWR('z', 1, struct zigcalc_req)                 /* 0xC00C7A01 */
#define ZIGCALC_SUB  _IOWR('z', 2, struct zigcalc_req)                 /* 0xC00C7A02 */
#define ZIGCALC_MULT _IOWR('z', 3, struct zigcalc_req)                 /* 0xC00C7A03 */
#define ZIGCALC_DIV  _IOWR('z', 4, struct zigcalc_req)                 /* 0xC00C7A04 */
```

Em Zig, a struct é declarada como `extern struct`, o que garante a ordem dos campos e o alinhamento da ABI C. Asserções em tempo de compilação conferem tamanho (12), alinhamento (4) e o deslocamento de cada campo. Os números de comando são calculados com `std.os.linux.IOCTL.IOWR`, que reproduz a codificação do kernel para cada arquitetura. Existem três barreiras contra divergência entre os lados:

1. as asserções `comptime` em `zigcalc_abi.zig`;
2. um teste unitário que confere os quatro números contra os valores do `_IOWR` em C;
3. na carga do módulo, `zigcalc_verificar_abi()` em C pergunta ao Zig se cada comando do header é reconhecido. Se algum não for, o `insmod` falha com `-EINVAL`.

Usamos `_IOWR` porque a struct trafega nos dois sentidos: `a` e `b` entram, `resultado` sai. Como o tamanho faz parte do número, um cliente compilado com uma struct diferente recebe `-ENOTTY` em vez de ter a memória interpretada errado. Esse caso é testado.

## 3.3 O código Zig do módulo

As operações usam os builtins `@addWithOverflow`, `@subWithOverflow` e `@mulWithOverflow`, que devolvem `{resultado, bit_de_overflow}` sem nunca entrar em *panic*:

```zig
pub fn soma(a: i32, b: i32) ErroCalculo!i32 {
    const r = @addWithOverflow(a, b);
    if (r[1] != 0) return error.Transbordamento;
    return r[0];
}

pub fn div(a: i32, b: i32) ErroCalculo!i32 {
    if (b == 0) return error.DivisaoPorZero;
    if (a == std.math.minInt(i32) and b == -1) return error.Transbordamento;
    return @divTrunc(a, b);
}
```

O caso `INT32_MIN / -1` precisa de atenção. O resultado, 2147483648, não cabe em `i32`, e no x86 a instrução `idiv` geraria uma exceção *#DE (divide error)* **dentro do kernel**. Por isso ele é barrado antes. A divisão trunca em direção a zero, como o `/` do C (`-7 / 2 = -3`).

A interface com o C é feita por funções `export`. Elas viram símbolos globais com convenção de chamada C, e na fronteira só passam tipos da ABI C (`c_uint`, `c_int` e ponteiro para `extern struct`):

```zig
export fn zig_comando_valido(cmd: c_uint) c_int {
    return @intFromBool(identificar(cmd) != null);
}

export fn zig_executar(cmd: c_uint, req: *Req) c_int {
    const op = identificar(cmd) orelse return negErrno(.NOTTY);
    req.resultado = calcular(op, req.a, req.b) catch |err| return errnoDe(err);
    return 0;
}
```

`errnoDe()` traduz `error.DivisaoPorZero` para `-EDOM` e `error.Transbordamento` para `-ERANGE`, usando `std.os.linux.E`. Os valores são os de `include/uapi/asm-generic/errno-base.h` (EFAULT=14, ENOTTY=25, EDOM=33, ERANGE=34; linhas 18, 29, 37 e 38). Em caso de erro, a struct não é alterada.

Duas decisões tornam o código Zig seguro no kernel:

* **Nenhum caminho de *panic* no objeto.** Dentro do kernel, um *panic* do Zig não tem para onde ir: não há stderr nem processo para abortar. Quando o alvo é *freestanding*, usamos `pub const panic = std.debug.no_panic`, que troca o handler padrão (que depende de stderr e de DWARF) por `@trap()` (`lib/std/debug/no_panic.zig`). Isso **não** é um erro de compilação: se sobrasse alguma verificação de segurança, ela viraria a instrução `ud2`, e no kernel isso é um Oops. A garantia vem de três coisas. Compilamos com `-O ReleaseSmall`, que não emite verificações implícitas. Transbordamento, divisão por zero e `INT32_MIN / -1` são tratados explicitamente no código. E o `Kbuild` confere com `objdump` que o objeto não tem nenhum `ud2`, e falha o build se tiver. Testamos essa trava colocando um `@panic` de propósito no código: o Zig compilou sem erro e o Kbuild recusou o objeto (`docs/evidencias/02b-travas-do-build.txt`). Nos testes em espaço de usuário, o handler padrão é usado.
* **Nenhum estado global mutável.** Cada chamada usa só os seus argumentos e a struct na pilha do kernel da própria chamada. Por isso as funções são reentrantes e não precisam de lock (ver questão 20).

## 3.4 A camada C

`zigcalc_init()`:

1. `zigcalc_verificar_abi()`: confere o contrato entre C e Zig.
2. `alloc_chrdev_region(&devt, 0, 1, "zigcalc")` (`fs/char_dev.c:236`): reserva um major livre. Na VM saiu o 245.
3. `cdev_init(&cdev, &zigcalc_fops)` e `cdev_add(&cdev, devt, 1)` (`char_dev.c:658` e `:479`): registram `(245, 0) → zigcalc_fops` no `cdev_map`.
4. `class_create("zigcalc")` e `device_create(...)` (`drivers/base/core.c:4488`): publicam o dispositivo no sysfs. O devtmpfs cria `/dev/zigcalc`, e o *uevent* aciona o mdev (seção 4.5). O callback `devnode` pede o modo 0666.

`zigcalc_exit()` desfaz tudo em ordem inversa: `device_destroy`, `class_destroy`, `cdev_del` e `unregister_chrdev_region`.

A `file_operations` define `.owner = THIS_MODULE`, que impede o `rmmod` enquanto houver descritor aberto, além de `.open`, `.release`, `.unlocked_ioctl = zigcalc_ioctl`, `.compat_ioctl = compat_ptr_ioctl` (para clientes 32 bits; `fs/ioctl.c:629`) e `.llseek = noop_llseek`.

O manipulador `zigcalc_ioctl()` executa quatro passos:

```c
if (!zig_comando_valido(cmd))                    return -ENOTTY;  /* 1. Zig */
if (copy_from_user(&req, uarg, sizeof(req)))     return -EFAULT;  /* 2. C   */
ret = zig_executar(cmd, &req);  if (ret)         return ret;      /* 3. Zig */
if (copy_to_user(uarg, &req, sizeof(req)))       return -EFAULT;  /* 4. C   */
return 0;
```

O comando é validado **antes** de tocar na memória do processo, então um comando desconhecido nunca provoca cópia. O ponteiro `arg` nunca é desreferenciado diretamente. As requisições são registradas com `pr_info_ratelimited`, que inclui PID, comando, operandos e resultado ou erro. A limitação de taxa impede que um processo inunde o log do kernel: cada ponto de chamada pode emitir no máximo 10 mensagens a cada 5 segundos (`DEFAULT_RATELIMIT_BURST` e `DEFAULT_RATELIMIT_INTERVAL`, `include/linux/ratelimit_types.h:9-10`; macro em `include/linux/printk.h:699-707`). Por isso, as requisições dos testes concorrentes não aparecem no `dmesg`. A prova de que elas foram executadas é o contador `zigcalc_total`, impresso no descarregamento: `320061` = 1 (cliente como `nobody`) + 9 (operações) + 50 (processos simultâneos) + 320.000 (threads) + 1 (`strace`).

## 3.5 Integração com o Kbuild

O `kernel/Kbuild` declara `obj-m := zigcalc.o` e `zigcalc-y := zigcalc_glue.o zigcalc_zig.o`. O Kbuild compila o C com o gcc e as flags do kernel em execução. O objeto Zig vem de regras próprias, escritas no formato do Kbuild (`cmd_*` + `$(call if_changed,...)`), que gravam o arquivo `.cmd` exigido pelo modpost e recompilam quando as flags mudam:

```
  CC [M]  zigcalc_glue.o
  ZIG     zigcalc_zig.s          zig build-obj ... -fno-emit-bin -femit-asm
  RETHUNK zigcalc_zig_rethunk.s  cada `ret` vira `jmp __x86_return_thunk`
  AS      zigcalc_zig.o          zig cc -c (+ verificação de ud2)
  LD [M]  zigcalc.o              cmd_ld_multi_m: ld -r com C + Zig (+ objtool)
  MODPOST Module.symvers         gera zigcalc.mod.c
  CC [M]  zigcalc.mod.o
  CC [M]  .module-common.o       vermagic e retpoline (scripts/module-common.c)
  LD [M]  zigcalc.ko             zigcalc.o + zigcalc.mod.o + .module-common.o
```

Os nomes acima são os do Linux 6.18. A regra que une os objetos de um módulo composto é `cmd_ld_multi_m` (`scripts/Makefile.build:492-493`), que chama o objtool sobre o resultado. Nas versões recentes, incluindo o 6.18, o `vermagic` e o `retpoline` não vêm mais do `.mod.c` gerado pelo modpost. Eles ficam num objeto comum, `.module-common.o`, compilado a partir de `scripts/module-common.c` (`MODULE_INFO(vermagic, VERMAGIC_STRING)`) e ligado em todo `.ko` (`scripts/Makefile.modfinal:28` e `:55`).

As flags do Zig e o motivo de cada uma:

| Flag | Motivo |
|--------------------------------------|------------------------------------------------------------|
| `-target x86_64-freestanding-none` | Sem sistema operacional e sem libc: nenhuma syscall nem runtime de usuário |
| `-mcmodel=kernel -fno-PIC` | Modelo de código do kernel: módulos ficam nos 2 GB superiores do espaço virtual |
| `-mno-red-zone` | Interrupções usam a pilha do kernel logo abaixo do `rsp`; a *red zone* seria corrompida |
| `-mcpu=x86_64-mmx-sse-sse2-avx-avx2+soft_float` | O kernel não salva registradores SIMD/FPU fora de `kernel_fpu_begin()` |
| `+retpoline+retpoline_external_thunk` | Desvios indiretos passam pelos *thunks* `__x86_indirect_thunk_*` (Spectre v2) |
| `-fno-stack-check -fno-stack-protector` | Sem `__zig_probe_stack` nem canário do Zig |
| `-fno-unwind-tables` | Sem `.eh_frame`: o kernel usa ORC, gerado pelo objtool |
| `-fno-strip` | Mantém um símbolo por função; sem isso o objtool recusa o objeto (seção 6.2) |
| `-O ReleaseSmall` | Sem verificações implícitas; os casos de erro são tratados explicitamente no código, e o Kbuild confere que não há `ud2` no objeto |

O passo `RETHUNK` só é ativado quando o kernel tem `CONFIG_MITIGATION_RETHUNK=y`, que é o caso do kernel do Alpine. Ele está explicado na seção 6.4.

O resultado foi conferido com `nm`. O `.ko` contém tanto as funções C (`zigcalc_ioctl`, `zigcalc_init`) quanto as funções Zig (`zig_executar`, `zig_comando_valido`, `zigcalc.identificar`), ver `docs/evidencias/02-build-modulo.txt`.

## 3.6 Cliente e ferramenta de teste

O cliente usa `std.os.linux.openat`, `ioctl` e `close` diretamente, sem libc. Assim, o `strace` mostra exatamente essas três chamadas. Ele converte o texto dos operandos em `i32` (isso é leitura da entrada, não cálculo), preenche a struct, passa o endereço dela como `arg` e traduz o `errno` em mensagem. Os códigos de saída são: 0 para sucesso, 1 quando o kernel recusa a operação, 2 para uso incorreto e 3 quando não consegue abrir o dispositivo.

O `zigcalc-sonda` gera requisições que o cliente nunca enviaria, para os testes de erro:

* `nr` inexistente;
* struct de tamanho diferente;
* outro número mágico;
* ponteiro `NULL`;
* ponteiro para endereço do kernel;
* 16 threads fazendo `ioctl` no **mesmo** descritor.

# 4. Testes e resultados

## 4.1 Bateria automatizada

`tests/test.sh`, executado como root na VM, cobre todos os testes da seção 8 do enunciado e mais alguns casos de borda:

| # | Teste | Resultado esperado | Obtido |
|----|--------------------------------------------|----------------------------|--------------------------|
| 1 | `insmod ./zigcalc.ko` | Sucesso | OK |
| 2 | `lsmod` | Módulo identificado | OK |
| 3 | `/dev/zigcalc` | Dispositivo de caractere disponível | OK (`crw-rw-rw-`, 245:0) |
| 3b | Permissão e uso sem root | Modo 0666; cliente roda como `nobody` | OK |
| 4 | Soma, subtração, multiplicação, divisão, negativos, truncamento, limites de `int32` | Resultados corretos | OK (9 casos) |
| 5 | `div 10 0`, `div 0 0` | `-EDOM`, "divisão por zero" | OK |
| 6 | `nr` inexistente, tamanho errado, mágico errado | `-ENOTTY` | OK (3 casos) |
| 7 | `INT_MAX+1`, `INT_MIN+(-1)`, `INT_MIN-1` (sub), `65536*65536`, `INT_MIN/-1` | `-ERANGE` | OK (5 casos) |
| 8 | Ponteiro `NULL` e ponteiro do kernel | `-EFAULT` | OK (2 casos) |
| 9 | 50 processos simultâneos; 16 threads × 20.000 ioctls no mesmo fd | Todos corretos | OK (320.000 requisições, 0 erros) |
| 10 | `strace` do cliente | `openat` / `ioctl` / `close` | OK |
| 11 | `rmmod`; `lsmod`; `/dev/zigcalc`; `/proc/devices`; cliente sem módulo | Recursos liberados | OK (5 verificações) |
| 12 | `dmesg` | Sem BUG/Oops/WARNING; registra carga e descarga | OK |

**Resultado: 36 testes, 36 aprovados.** No descarregamento, o módulo registrou `320061 operações concluídas com sucesso`, que é exatamente a soma das operações válidas da bateria. Além disso, os testes unitários das operações em Zig foram executados **fora do kernel** antes da integração (`zig build test`: 10/10), conforme a Etapa 2. As saídas completas de cada execução estão em `docs/evidencias/`. O Apêndice A lista cada arquivo e indica qual é a execução final.

![Final da bateria `tests/test.sh`: strace, descarregamento, dmesg completo da execução e resumo 36/36.](prints/05-test-sh.png)

## 4.2 Carregamento e operações

![`insmod` (sucesso silencioso), `lsmod` e o nó `/dev/zigcalc` com major 245 e minor 0.](prints/01-carregamento.png)

O `modinfo` confirma `vermagic: 6.18.64-0-virt SMP preempt mod_unload modversions`, igual ao do kernel em execução, e `retpoline: Y`. Na carga, o kernel registra `loading out-of-tree module taints kernel` e `module verification failed: signature and/or required key missing`. Esses avisos são esperados: o módulo foi compilado fora da árvore e não foi assinado. Como o kernel tem `CONFIG_MODULE_SIG=y` mas não `CONFIG_MODULE_SIG_FORCE`, ele carrega o módulo e só marca o kernel como *tainted*. Os dois avisos vêm de `module_augment_kernel_taints()` (`kernel/module/main.c:2529`): o de módulo fora da árvore nas linhas 2534-2539 (`TAINT_OOT_MODULE`) e o de módulo sem assinatura nas linhas 2563-2569 (`TAINT_UNSIGNED_MODULE`).

![As quatro operações, divisão por zero e transbordamento, executadas por um usuário comum.](prints/02-operacoes.png)

## 4.3 Investigação com strace (Etapa 7)

![`strace -e trace=openat,ioctl,close ./zigcalc soma 10 20`](prints/03-strace.png)

| Pergunta do enunciado | Linha do `strace` | Interpretação |
|----------------------|--------------------------------------|----------------------------------|
| Abertura do dispositivo | <code>openat(AT_FDCWD, \"/dev/zigcalc\", O_RDWR&#124;O_CLOEXEC) = 3</code> | Caminho absoluto, então o `AT_FDCWD` é ignorado (ele só teria efeito com caminho relativo); leitura e escrita; fecha em `exec` |
| Descritor utilizado | `= 3` | 0, 1 e 2 são stdin, stdout e stderr; 3 é o primeiro livre |
| Chamada `ioctl` | `ioctl(3, ..., 0x7ffd33ae98e8)` | O terceiro argumento é o endereço da struct **na pilha do processo** |
| Comando enviado | <code>_IOC(_IOC_READ&#124;_IOC_WRITE, 0x7a, 0x1, 0xc)</code> | `_IOWR('z', 1, 12 bytes)` = `ZIGCALC_SOMA` = `0xC00C7A01` |
| Valor retornado | `= 0` | Sucesso; o resultado voltou **dentro da struct**, não no retorno |
| Fechamento | `close(3) = 0` | Descritor liberado |

Nos casos de erro, o mesmo `ioctl` retorna `-1 EDOM (Domain error)`, `-1 ERANGE (Result not representable)`, `-1 ENOTTY (Not a tty)` ou `-1 EFAULT (Bad address)` (`docs/evidencias/06-etapa7-cliente-e-strace.txt`). O kernel devolveu `-errno` em `rax`, e a camada de syscall da libc, ou do `std.os.linux` no nosso caso, transforma isso em `errno`. O `strace` mostra o código com o nome simbólico.

O `strace -e trace=all` mostra **todas** as syscalls do processo. Antes do `openat`, só aparecem `execve`, `mmap`/`munmap`, `arch_prctl`, `prlimit64`, `sigaltstack`, `rt_sigaction` e `sched_getaffinity` (inicialização do runtime Zig). Depois vem um `writev` para imprimir o resultado. **Não existe nenhuma chamada de sistema que faça a soma.**

### Questão fundamental: por que aparece `ioctl` e não `zig_soma`?

Porque `zig_soma` **não é uma chamada de sistema**, e nem existe como símbolo visível ao processo. O `strace` usa `ptrace` para interceptar a fronteira usuário→kernel, ou seja, cada instrução `syscall` executada pelo processo, e lê o número em `rax`. O cliente só executa `syscall` com `rax = 16` (`sys_ioctl`, `syscall_64.tbl:28`). Tudo o que acontece depois disso é **código interno do kernel**, invisível ao `strace`: são chamadas de função comuns em ring 0, que nenhum processo consegue enxergar ou chamar diretamente.

O caminho até a função Zig é este:

1. O cliente executa `syscall` com `rax=16`, `rdi=3`, `rsi=0xC00C7A01` e `rdx=&req`.
2. A CPU vai para ring 0 em `entry_SYSCALL_64` (`arch/x86/entry/entry_64.S:87`), que salva os registradores em `pt_regs` e chama `do_syscall_64` (`arch/x86/entry/syscall_64.c:87`).
3. `x64_sys_call()` (`syscall_64.c:35`) usa o número 16 para chamar `__x64_sys_ioctl`, gerado por `SYSCALL_DEFINE3(ioctl, ...)` (`fs/ioctl.c:583`).
4. `sys_ioctl` converte o número 3 em `struct file *` (`CLASS(fd, f)(fd)`), passa pelo LSM (`security_file_ioctl`, linha 591) e chama `do_vfs_ioctl()` (linha 492), que trata os comandos genéricos (`FIOCLEX`, `FIONBIO`...). Como `0xC00C7A01` não é genérico, ele devolve `-ENOIOCTLCMD`, e `sys_ioctl` chama `vfs_ioctl()` (linha 44).
5. `vfs_ioctl()` executa `filp->f_op->unlocked_ioctl(filp, cmd, arg)` (linha 51). Esse ponteiro aponta para `zigcalc_ioctl`, porque no `open` a `f_op` do arquivo foi trocada pela `zigcalc_fops` (seção 5.1).
6. `zigcalc_ioctl()` (C) chama `zig_comando_valido()` e `zig_executar()`, que são símbolos do objeto Zig ligado no mesmo `.ko`. Por fim, `calcular()` → `soma()` → `@addWithOverflow`.
7. O retorno sobe pela mesma pilha até `do_syscall_64`, que grava 0 em `regs->ax`, e `sysretq` devolve o controle ao processo.

A "nova funcionalidade" não precisou de uma syscall nova porque `ioctl` funciona como um **ponto de extensão**: o número da syscall é fixo, e o despacho para o código do driver é feito **pelo arquivo**, através de um ponteiro de função na `file_operations`.

## 4.4 Log do kernel

![`dmesg`: cada requisição com PID, comando, operandos e resultado; -33 = EDOM, -34 = ERANGE.](prints/04-dmesg.png)

Para um usuário comum, o `dmesg` falha com `klogctl: Operation not permitted`, porque o kernel do Alpine tem `CONFIG_SECURITY_DMESG_RESTRICT=y` (`dmesg_restrict=1`, `kernel/printk/printk.c:601`). `check_syslog_permissions()` (linha 615) exige `CAP_SYSLOG`. Isso impede que processos sem privilégio leiam o log do kernel, que pode conter endereços e outras informações sensíveis.

## 4.5 Como o /dev/zigcalc foi disponibilizado

O nó apareceu automaticamente, sem `mknod`. O caminho, conferido na VM (`docs/evidencias/05-investigacao-dev-mdev.txt`):

1. `device_create()` → `device_add()` (`drivers/base/core.c:3641`) chama `devtmpfs_create_node(dev)` (linha 3733). O **devtmpfs**, um sistema de arquivos mantido pelo próprio kernel e montado em `/dev`, cria o nó com `vfs_mknod` (`drivers/base/devtmpfs.c:284`). O modo vem de `device_get_devnode()` (`core.c:4048`), que consulta o callback `class->devnode` (linha 4064), e o nosso devolve 0666.
2. Em seguida, `kobject_uevent(&dev->kobj, KOBJ_ADD)` (`core.c:3740`) emite um *uevent*. Como o kernel tem `CONFIG_UEVENT_HELPER=y`, `kobject_uevent_env()` executa o programa de `/proc/sys/kernel/hotplug` (`lib/kobject_uevent.c:613-632`, `call_usermodehelper_exec`). No Alpine, esse programa é `/sbin/mdev` (busybox).
3. O **mdev** aplica as regras de `/etc/mdev.conf`. Sem regra para `zigcalc`, ele usa o padrão `root:root 0660`, e o nó saiu `crw-rw----`. Com a regra `zigcalc root:root 0666`, colocada antes da regra `$MODALIAS`, o nó sai `crw-rw-rw-`, e o cliente funciona sem root (`docs/evidencias/05b-regra-mdev.txt`).

Quem monta o devtmpfs em `/dev` no Alpine não é o kernel. O kernel tem `CONFIG_DEVTMPFS_MOUNT=y`, mas essa opção só tem efeito quando o próprio kernel monta a raiz: `devtmpfs_mount()` é chamada por `prepare_namespace()` (`init/do_mounts.c:493`), e `prepare_namespace()` só roda quando não há um `/init` no initramfs (`init/main.c:1565-1570`). O Alpine dá boot com initramfs (`initrd=initramfs-virt`). Por isso, quem monta o `/dev` é o script `init` do initramfs (`mount -t devtmpfs ... devtmpfs /dev`, em `/usr/share/mkinitfs/initramfs-init:539`), que depois move a montagem para a raiz real. Em seguida, o serviço `devfs` do OpenRC a remonta com `size=10M`, o tamanho que aparece em `/proc/mounts` (`size=10240k`). É também um serviço do OpenRC, o `mdev`, que grava `/sbin/mdev` em `/proc/sys/kernel/hotplug` (`/etc/init.d/mdev:15`).

No `rmmod`, `device_destroy()` remove o nó (`devtmpfs_delete_node`, `core.c:3942`), e `unregister_chrdev_region()` libera o major, que some de `/proc/devices`. As duas coisas foram verificadas pelo teste 11.

# 5. Investigação do kernel Linux

## 5.1 Etapa 1: arquivos e funções localizados

| # | Item pedido | Onde (Linux 6.18.64) | Responsabilidade |
|----|------------------|------------------------------------------|------------------------------------------|
| 1 | `struct file_operations` | `include/linux/fs.h:2347` | Tabela de ponteiros de função que um driver ou sistema de arquivos implementa (`open`, `read`, `write`, `unlocked_ioctl`, `release`...) |
| 2 | Campo `unlocked_ioctl` | `include/linux/fs.h:2359` | `long (*unlocked_ioctl)(struct file *, unsigned int, unsigned long);`. "Unlocked" porque, ao contrário do antigo `.ioctl`, é chamado **sem** o *Big Kernel Lock*; a sincronização é responsabilidade do driver. `compat_ioctl` (linha 2360) atende processos 32 bits |
| 3 | Implementação da syscall `ioctl` | `fs/ioctl.c:583` `SYSCALL_DEFINE3(ioctl, ...)`; `do_vfs_ioctl()` :492; `vfs_ioctl()` :44 | Obtém a `struct file` do descritor, chama o LSM, trata comandos genéricos e despacha para `f_op->unlocked_ioctl`. Se não houver handler, devolve `-ENOTTY` |
| 3b | Tabela de syscalls | `arch/x86/entry/syscalls/syscall_64.tbl:28` (`16 64 ioctl sys_ioctl`); `arch/x86/entry/entry_64.S:87`; `arch/x86/entry/syscall_64.c:35,87` | Número da chamada, ponto de entrada em assembly e despacho |
| 4 | Como o kernel encontra o manipulador do dispositivo | `fs/inode.c:2571` `init_special_inode()`; `fs/open.c:903` `do_dentry_open()`; `fs/char_dev.c:373` `chrdev_open()`; `char_dev.c:452` `def_chr_fops` | Ver o roteiro abaixo |
| 4b | Registro do dispositivo | `fs/char_dev.c:236` `alloc_chrdev_region()`; `:658` `cdev_init()`; `:479` `cdev_add()`; `:601` `cdev_del()`; `:311` `unregister_chrdev_region()` | Reservam o `dev_t` e inserem ou removem `(major, minor) → cdev` no `cdev_map` |
| 5 | Transferência usuário↔kernel | `include/linux/uaccess.h:205` `copy_from_user()`, `:217` `copy_to_user()`; `lib/usercopy.c:16,24`; `uaccess.h:159` `_inline_copy_from_user()`; `arch/x86/include/asm/uaccess_64.h:119` `copy_user_generic()`; `arch/x86/lib/copy_user_64.S:34`; `arch/x86/mm/extable.c:157,299`; `arch/x86/mm/fault.c:719` | Verificam ou mascaram o endereço, abrem a janela de acesso (SMAP), copiam e tratam falhas de página pela tabela de exceções |

**Como o kernel encontra o manipulador do dispositivo:**

1. Quando o devtmpfs cria `/dev/zigcalc`, o inode do tipo `S_IFCHR` é inicializado por `init_special_inode()`, que faz `inode->i_fop = &def_chr_fops` e `inode->i_rdev = 245:0` (`fs/inode.c:2575-2577`). Todo dispositivo de caractere começa com as **mesmas** operações genéricas, cuja única função útil é `.open = chrdev_open` (`fs/char_dev.c:452-453`).
2. `openat` → `do_sys_openat2()` (`fs/open.c:1420`) → `do_filp_open()` → `path_openat()` → `do_open()` → `vfs_open()` (`fs/namei.c:4156, 4117, 3930, 3974`) → `do_dentry_open()` (`fs/open.c:903`), que copia `inode->i_fop` para `file->f_op` (linha 936) e chama `f_op->open` (linhas 963-965), ou seja, `chrdev_open()`.
3. `chrdev_open()` (`fs/char_dev.c:373`) procura o `cdev` pelo número do dispositivo: `kobj_lookup(cdev_map, inode->i_rdev, &idx)` (linha 386). Depois guarda o resultado em `inode->i_cdev`, para não buscar de novo, e **troca as operações do arquivo** com `replace_fops(filp, fops_get(p->ops))` (linhas 408-412). `p->ops` é a `zigcalc_fops` registrada pelo `cdev_init`. Por fim, chama o nosso `zigcalc_open()` (linhas 413-414).
4. `do_sys_openat2()` instala a `struct file` na tabela de descritores do processo com `fd_install()` (`fs/file.c:652`) e devolve o número 3.
5. A partir daí, `fd 3` → `struct file` → `f_op = &zigcalc_fops`, e todo `ioctl` nesse descritor chega a `zigcalc_ioctl`.

## 5.2 Respostas às questões obrigatórias

### 9.1 Arquitetura do Linux

**1. Qual é a diferença entre espaço de usuário e espaço de kernel?**

São duas regiões do espaço de endereçamento virtual, com privilégios diferentes. O **espaço de usuário** é a metade inferior do espaço virtual (até `USER_PTR_MAX`, ver `arch/x86/include/asm/uaccess_64.h:21,56`). Ele é próprio de cada processo, e o código ali roda em ring 3. O **espaço de kernel** é a metade superior, compartilhada por todos os processos, com páginas marcadas como *supervisor*. Ali roda o kernel e os módulos, em ring 0, com acesso a todo o hardware e a toda a memória física.

A diferença não é só de endereço. Em ring 3 o processador recusa instruções privilegiadas e o acesso a páginas de supervisor, e um erro afeta só aquele processo. Em ring 0 não há essa proteção. O kernel da VM tem suporte a PTI (`CONFIG_MITIGATION_PAGE_TABLE_ISOLATION=y`). Com o PTI ativo, as páginas do kernel nem ficam mapeadas enquanto o processo executa, e `SWITCH_TO_KERNEL_CR3` (`entry_64.S:94`) troca de tabela de páginas a cada entrada no kernel. Mas o PTI só é ativado em processadores vulneráveis ao Meltdown (`pti_check_boottime_disable()`, `arch/x86/mm/pti.c:99-102`). Caso contrário, a macro vira um salto que pula a troca (`ALTERNATIVE "jmp .Lend_\@", "", X86_FEATURE_PTI`, `arch/x86/entry/calling.h:174`). É o caso da nossa VM: o processador é um AMD Ryzen 7 5700X, e `/sys/devices/system/cpu/vulnerabilities/meltdown` mostra `Not affected`. Aqui, então, a proteção das páginas do kernel vem do bit de *supervisor* nas tabelas de páginas. No nosso projeto, `zigcalc` e o `struct zigcalc_req` original vivem no espaço de usuário (o endereço `0x7ffd33ae98e8` do strace). Já `zigcalc_ioctl`, `zig_executar` e a cópia da struct, na pilha do kernel, vivem no espaço de kernel.

**2. Por que um programa comum não pode executar diretamente uma função do kernel?**

Por duas barreiras de hardware e duas de software:

1. **Privilégio (hardware):** o código do kernel roda em ring 0, e uma chamada (`call`) a partir de ring 3 continua em ring 3. Não existe forma de subir de privilégio por um salto comum.
2. **Mapeamento (hardware):** as páginas do kernel são de supervisor (e, em CPUs com PTI ativo, nem estão mapeadas; ver questão 1). Um `call` para `zig_executar` causaria falha de página, e o processo receberia `SIGSEGV`.
3. **Pontos de entrada (software):** o kernel só aceita entradas pelos pontos que ele mesmo configurou: o vetor de `syscall` (`MSR_LSTAR` → `entry_SYSCALL_64`), as interrupções e as exceções. Assim, ele valida cada argumento antes de agir.
4. **Endereço desconhecido (software, por obscuridade):** com KASLR (`CONFIG_RANDOMIZE_BASE=y`), o kernel sorteia no boot o endereço onde ele e os módulos ficam. Isso não impede a chamada, só dificulta saber o endereço. Mesmo que o processo descobrisse o endereço de `zig_executar`, as barreiras 1 e 2 continuariam valendo. O KASLR serve contra ataques que já conseguiram algum controle do kernel e precisam de endereços.

A única forma de "chamar" uma função do kernel é por uma syscall que, internamente, chegue até ela. É o que o `ioctl` faz no nosso caso.

**3. O que acontece com o nível de privilégio do processador durante uma chamada de sistema?**

A instrução `syscall`, atomicamente:

* salva o `rip` de retorno em `rcx` e as flags em `r11`;
* aplica a máscara `MSR_FMASK` às flags (o que desliga interrupções e o bit AC);
* carrega CS e SS de kernel a partir de `MSR_STAR`, passando o CPL de **3 para 0**;
* salta para o endereço de `MSR_LSTAR`, que é `entry_SYSCALL_64` (`arch/x86/entry/entry_64.S:87`).

Repare que a pilha **não** é trocada pelo hardware. Por isso o código de entrada faz `swapgs` (linha 91) para acessar os dados por CPU, troca para a tabela de páginas do kernel quando o PTI está ativo (`SWITCH_TO_KERNEL_CR3`, linha 94), troca para a pilha de kernel da tarefa e salva os registradores em `struct pt_regs`. `do_syscall_64` (`syscall_64.c:87`) executa a chamada em ring 0. Na volta, normalmente `sysretq` (`entry_64.S:166`) restaura `rip` e flags e volta para CPL 3. Quando isso não é seguro (por exemplo, `rcx` diferente de `rip`, ou endereço de retorno não canônico), `do_syscall_64` devolve `false`, e a volta é feita por `iretq` (`entry_64.S:659`). Durante todo o `ioctl`, inclusive na execução do código Zig, o processador está em ring 0, **no contexto do processo que fez a chamada**: `current` é o processo `zigcalc`, e é por isso que o log mostra o PID dele.

**4. Qual é a diferença entre uma função do kernel e uma chamada de sistema?**

Uma **função do kernel** é uma função comum de C (ou, aqui, de Zig) que roda em ring 0 e só pode ser chamada por outro código em ring 0, com `call`. Ela não tem número, não valida que os argumentos vêm de um processo, e muitas nem são exportadas. Exemplos: `vfs_ioctl`, `chrdev_open`, `zig_executar`. Uma **chamada de sistema** é um ponto de entrada **público e estável**. Ela tem um número na tabela (`syscall_64.tbl`), uma convenção de passagem de argumentos por registradores, é definida com `SYSCALL_DEFINEn` e trata a entrada como não confiável. É parte da ABI do Linux com os programas, e não muda entre versões. Uma syscall é implementada **por meio de** várias funções do kernel. No `strace` aparecem só as syscalls (`openat`, `ioctl`, `close`), nunca as funções internas, e por isso `zig_soma`/`zig_executar` não aparece (seção 4.3).

**5. O que é um módulo carregável do kernel?**

É um objeto ELF relocável (`.ko`) com código que passa a fazer parte do kernel em execução, sem recompilar nem reiniciar. O carregamento acontece pela syscall `finit_module` (`kernel/module/main.c:3751`) → `load_module()` (linha 3370):

* verifica a assinatura (`module_sig_check`, linha 3390);
* confere o **vermagic** (`check_modinfo` → `same_magic`, linha 2605; `kernel/module/version.c:97`). Como o kernel usa `CONFIG_MODVERSIONS`, `same_magic()` ignora a primeira parte da string, que é a versão, e compara só o resto (`SMP preempt mod_unload modversions`). A compatibilidade de cada símbolo importado é conferida pelo seu CRC, em `check_version()` (`version.c:13`);
* aloca memória para as seções (`module_memory_alloc`, linha 1312);
* resolve os símbolos indefinidos contra os exportados pelo kernel (`simplify_symbols`, linha 1513). No `zigcalc.ko` são 21, entre eles `_copy_from_user`, `cdev_add` e `__x86_return_thunk`;
* aplica as relocações (`apply_relocations`, linha 1591) e os ajustes de arquitetura (`module_finalize`, `arch/x86/kernel/module.c:238`);
* chama a inicialização (`do_init_module` → `do_one_initcall(mod->init)`, linha 3058).

`module_init(zigcalc_init)` cria o alias `init_module` (`include/linux/module.h:131`), e o modpost gera `zigcalc.mod.c` com a `struct module __this_module` na seção `.gnu.linkonce.this_module`, que aponta para `init_module`/`cleanup_module`. O `vermagic` vem de outro objeto, o `.module-common.o` (seção 3.5). A partir daí, o código do módulo é indistinguível do resto do kernel: mesmo espaço de endereçamento, mesmo privilégio, mesmas estruturas. O `rmmod` (`delete_module`, linha 776) chama `mod->exit()` (linha 835) e libera a memória.

### 9.2 Comunicação utilizando ioctl

**6. Por que foi possível implementar uma nova funcionalidade sem criar uma syscall?**

Porque o Linux já tem **pontos de extensão** em que a syscall é fixa e o comportamento é definido por quem implementa o arquivo. A `ioctl` não sabe somar. Ela só encontra a `struct file` do descritor e chama o ponteiro `f_op->unlocked_ioctl` (`fs/ioctl.c:51`). Quem preenche esse ponteiro é o driver, e um driver pode ser um módulo carregado em tempo de execução. Assim, `sys_ioctl` continua sendo a syscall 16, e a nova funcionalidade entra por **dados**: um `cdev` registrado no `cdev_map` e uma `file_operations` com o nosso handler. É o mesmo mecanismo do VFS que permite ao `read` funcionar para ext4, pipes e terminais. Nada na tabela de syscalls nem no código-fonte original do kernel foi alterado.

**7. Qual é o papel da chamada ioctl(2)?**

É o canal de **controle** dos dispositivos, para tudo o que não se encaixa em `read`/`write` como fluxo de bytes: configurar um terminal, ejetar um disco, ou, no nosso caso, executar uma operação com parâmetros estruturados. A interface é `ioctl(fd, cmd, arg)`: `fd` escolhe o dispositivo, `cmd` escolhe a operação, e `arg` é um inteiro ou um endereço de memória do processo. O kernel não interpreta `cmd` nem `arg`, além dos comandos genéricos de `do_vfs_ioctl` (`fs/ioctl.c:492`), e repassa os dois ao driver. A convenção `_IO`/`_IOR`/`_IOW`/`_IOWR` codifica no próprio número a direção e o tamanho dos dados. Isso permite que ferramentas como o `strace` decodifiquem o comando, e que o driver rejeite argumentos com tamanho diferente do esperado. Se o driver não reconhece o comando, o retorno convencional é `-ENOTTY` (`vfs_ioctl`, `fs/ioctl.c:46-53`). Para nós, `ioctl` é a única forma de o cliente passar `a` e `b` e receber `resultado` numa única chamada atômica.

**8. Como o kernel identifica o dispositivo que deverá receber uma requisição?**

Pelo **descritor de arquivo**, que leva à `struct file` aberta no `open`, e não pelo nome. O descritor `3` é um índice na tabela de arquivos do processo. `sys_ioctl` o converte em `struct file *` com `CLASS(fd, f)(fd)` (`fs/ioctl.c:585`) e devolve `-EBADF` se ele não existir. A `struct file` já carrega `f_op = &zigcalc_fops`, definida no momento do `open`. Ali, o inode de `/dev/zigcalc` forneceu o número do dispositivo (`i_rdev = 245:0`), e `chrdev_open` achou o `cdev` correspondente no `cdev_map` (`fs/char_dev.c:386`). Ou seja, a identificação acontece **uma vez**, na abertura, pelo par major:minor. Cada `ioctl` só segue o ponteiro já resolvido. O minor também fica disponível ao driver (`iminor(inode)`), para um mesmo driver atender vários dispositivos; o nosso só usa o minor 0.

**9. Como o kernel encontra o manipulador unlocked_ioctl?**

Seguindo ponteiros montados no `open`:

1. `init_special_inode()` dá a todo inode de caractere `i_fop = &def_chr_fops` (`fs/inode.c:2576`).
2. `do_dentry_open()` copia isso para `file->f_op` e chama `chrdev_open` (`fs/open.c:936, 963`).
3. `chrdev_open` busca o `cdev` registrado por `cdev_add` e executa `replace_fops(filp, p->ops)` (`fs/char_dev.c:408-412`). A partir daí, `filp->f_op == &zigcalc_fops`.

No `ioctl`, `vfs_ioctl()` testa `if (!filp->f_op->unlocked_ioctl)` e chama `filp->f_op->unlocked_ioctl(filp, cmd, arg)` (`fs/ioctl.c:48, 51`), que é o nosso `zigcalc_ioctl`. É um despacho por **ponteiro de função**, o equivalente em C a um método virtual. O `.owner = THIS_MODULE` faz o `fops_get()` incrementar o contador de referências do módulo enquanto o arquivo está aberto, o que impede que o código do handler seja descarregado durante o uso.

**10. Por que ponteiros provenientes de espaço de usuário exigem tratamento especial?**

Porque o valor vem de um processo **não confiável** e só faz sentido no espaço de endereçamento **dele**. Desreferenciar `arg` diretamente no kernel teria vários problemas:

* **Endereço do kernel:** o processo poderia passar `0xffff888000000000` e fazer o kernel ler ou gravar a própria memória, uma escalada de privilégio clássica. Testamos exatamente esse caso.
* **Endereço inválido ou não mapeado:** `NULL`, ou uma página que o processo liberou. Um acesso direto causaria um page fault em ring 0, que vira **Oops**.
* **Memória que muda durante o uso** (TOCTOU): outra thread do mesmo processo pode alterar a struct entre a validação e o uso. Por isso o módulo copia a struct **uma vez** e trabalha só com a cópia.
* **SMAP:** em CPUs que o oferecem, o kernel nem tem permissão de ler ou gravar dados em páginas de usuário fora de uma janela explicitamente aberta (`stac`/`clac`). O `do_user_addr_fault()` trata o acesso fora dessa janela como bug (`arch/x86/mm/fault.c:1253-1255`). O SMEP é parecido, mas protege a execução: impede o kernel de executar código que está em páginas de usuário.
* **Especulação (Spectre v1):** uma checagem de limite pode ser ignorada especulativamente.

Por isso, o ponteiro é anotado como `void __user *` no glue C, para o `sparse` acusar uso direto. No Zig, ele nunca chega: o código Zig só recebe o endereço da **cópia** na pilha do kernel. Toda a leitura e escrita da memória do processo passa por `copy_from_user`/`copy_to_user`.

**11. Qual é a finalidade das funções copy_from_user() e copy_to_user()?**

Copiar com segurança entre a memória do processo e a do kernel, **sem que um endereço ruim derrube o kernel**. Elas devolvem o número de bytes **não** copiados: 0 é sucesso, e qualquer outro valor é convertido por nós em `-EFAULT`. No Linux 6.18/x86_64, o caminho é este:

1. `copy_from_user()` (`include/linux/uaccess.h:205`) chama `check_copy_size()` (`include/linux/ucopysize.h:45`). Ela usa o tamanho do destino conhecido pelo compilador (`__builtin_object_size`) para recusar uma cópia maior que o buffer do kernel, e chama `check_object_size()` (linha 59), que só faz a verificação em tempo de execução quando o kernel tem `CONFIG_HARDENED_USERCOPY=y` (linhas 8-29). Depois chama `_copy_from_user()` (`lib/usercopy.c:16`), que chama `_inline_copy_from_user()` (`uaccess.h:159`).
2. Como o x86_64 suporta mascaramento (`can_do_masked_user_access()`, `uaccess.h:37`), o endereço passa por `mask_user_address()` (`arch/x86/include/asm/uaccess_64.h`): qualquer valor acima de `USER_PTR_MAX` é **substituído** por `USER_PTR_MAX`, um endereço que nunca é mapeado. Isso dispensa o `access_ok()` e a barreira de especulação. Em arquiteturas sem mascaramento, o caminho usa `access_ok()` + `barrier_nospec()` (linhas 168-175). O `copy_to_user()` não usa mascaramento: `_inline_copy_to_user()` confere o destino com `access_ok()` (linha 195) e, se a cópia falhar, também é recuperado pela tabela de exceções.
3. `raw_copy_from_user()` → `copy_user_generic()` (`uaccess_64.h:119`) abre a janela de acesso com `stac()`, copia com `rep movsb` (ou `rep_movs_alternative`, `arch/x86/lib/copy_user_64.S:34`) e fecha com `clac()`. A instrução de cópia é registrada com `_ASM_EXTABLE_UA` na **tabela de exceções** do kernel.
4. Se a cópia causar um page fault (endereço não mapeado), `do_user_addr_fault()` → `__bad_area_nosemaphore()` → `kernelmode_fixup_or_oops()` (`arch/x86/mm/fault.c:719`) chama `fixup_exception()` (`arch/x86/mm/extable.c:299`). Essa função encontra a entrada da instrução, aplica `ex_handler_uaccess` (linha 157) e retoma a execução no código de recuperação, **em vez de** gerar um Oops. A cópia termina devolvendo os bytes faltantes, e o destino restante é zerado (`uaccess.h:183`), para não vazar lixo da pilha do kernel.

Os dois testes de `-EFAULT` exercitaram esse mecanismo. Com `arg = NULL`, a cópia de 12 bytes a partir do endereço 0 gerou um page fault recuperado pela tabela de exceções. Com `arg = 0xffff888000000000`, o mascaramento trocou o endereço por `USER_PTR_MAX` antes da cópia, então **a memória do kernel nunca foi lida**, e a falha seguiu o mesmo caminho de recuperação. O `dmesg` registrou `ponteiro de usuário inválido ... -> -EFAULT` nos dois casos, sem nenhum Oops ou WARNING.

### 9.3 Zig e o kernel Linux

**12. Por que foi necessário utilizar uma ABI compatível com C?**

Porque o kernel e o glue são C, e o código Zig precisa ser chamado por eles **a partir de outro compilador**. Uma chamada entre dois objetos compilados separadamente só funciona se os dois lados concordarem sobre o **nome do símbolo**, a **convenção de chamada** (quais registradores levam os argumentos e o retorno, quem salva o quê; no x86_64 é a System V AMD64) e o **layout dos dados**. As funções Zig comuns não têm ABI garantida: o compilador pode mudar a convenção, os nomes são qualificados (`zigcalc.identificar`) e as structs podem ter os campos reordenados. Com `export fn`, o Zig gera um símbolo global com o nome exato (`zig_executar`) e `callconv(.c)`. Com `extern struct`, ele mantém a ordem e o alinhamento de C. Usamos também só tipos com equivalente direto em C (`c_int`, `c_uint`, `i32`, ponteiros) e devolvemos códigos de erro como inteiros, porque os *error unions* do Zig não existem em C. Sem isso, o `ld -r` até uniria os objetos, mas o C passaria `cmd` e `req` nos registradores errados, ou leria `resultado` na posição errada. O teste `comptime` de offsets e a verificação na carga do módulo (seção 3.2) existem justamente para detectar esse tipo de quebra.

**13. Qual é a diferença entre compilar um programa Zig convencional e produzir código objeto para o kernel?**

Um programa convencional (`zig build` do cliente) visa `x86_64-linux` e, como não usa libc, sai como executável estático. Ele tem ponto de entrada `_start`, runtime do Zig (inicialização da pilha, tratamento de sinais, *panic handler* que imprime a pilha e aborta), chamadas de sistema, alocador e tabelas de unwind. O resultado é um executável ligado e completo. O código para o kernel é um **objeto relocável** (`build-obj`) para `x86_64-freestanding-none`: sem SO nem libc, sem `_start`, sem runtime, e todas as dependências são resolvidas depois, pelo `ld -r` do Kbuild e pelo carregador de módulos. Além disso, ele precisa obedecer às restrições do ambiente do kernel:

* modelo de código `kernel` e sem PIC;
* sem *red zone*;
* sem registradores SSE/AVX;
* retpolines para desvios indiretos;
* sem *stack probe* e sem *stack protector* próprio;
* sem `.eh_frame`;
* e, nesse kernel, retornos por `__x86_return_thunk`.

Por fim, o programa convencional pode entrar em *panic* e abortar o processo. O objeto do kernel não pode. Por isso usamos aritmética explícita e `-O ReleaseSmall`, que não emite verificações implícitas. O `no_panic` reduz o handler a `@trap()`, e o Kbuild recusa o objeto se sobrar algum `ud2` (seção 3.3). O cliente compilado é um ELF executável de 3,8 MB. O objeto Zig do módulo tem 0x12e bytes de `.text`, sem nenhuma dependência além de `__x86_return_thunk`.

**14. Por que determinadas funcionalidades da biblioteca padrão Zig não são apropriadas para utilização no kernel?**

Porque grande parte da `std` pressupõe um sistema operacional **por baixo**, e no kernel o código **é** o sistema operacional:

* **E/S, arquivos, processos e rede** (`std.Io`, `std.fs`, `std.process`) fazem syscalls. No kernel não há para quem fazer syscall, e uma instrução `syscall` em ring 0 não faz sentido.
* **Alocadores** (`std.heap.page_allocator`, `std.heap.DebugAllocator`) usam `mmap`. No kernel, a memória vem de `kmalloc`/`vmalloc`, com regras de contexto (`GFP_KERNEL` pode dormir, `GFP_ATOMIC` não).
* **Threads e sincronização** (`std.Thread`, `Mutex` sobre `futex`) dependem do escalonador de usuário. No kernel existem `spinlock`, `mutex` e RCU próprios.
* **Panic handler padrão, `std.debug.print` e stack traces** escrevem em stderr e leem DWARF. No kernel, o log é `printk`, e um panic seria fatal para a máquina.
* **Ponto flutuante e SIMD**, que algumas rotinas da `std` podem usar (por exemplo, formatação de floats ou `memcpy` vetorizado), são proibidos sem `kernel_fpu_begin()`.
* **Variáveis *thread-local*** dependem de `fs` e TLS de usuário.
* Código que **pode dormir** ou **alocar** não pode ser usado em contexto atômico.

O que é seguro são as partes puramente computacionais e resolvidas em tempo de compilação: os builtins (`@addWithOverflow`, `@divTrunc`), `std.math.minInt`, `std.enums.values` e `std.os.linux.IOCTL`/`E`, que só calculam constantes. Foi só isso que o `zigcalc.zig` usou, e o objeto gerado confirma: nenhuma referência externa da `std`.

**15. Como o Kbuild incorpora código objeto produzido pelo compilador Zig?**

O Kbuild não conhece o Zig. Ele trata `zigcalc_zig.o` como um objeto qualquer da lista `zigcalc-y`:

1. O `make -C /lib/modules/$(uname -r)/build M=.../kernel modules` lê o nosso `Kbuild`, que declara o módulo composto `obj-m := zigcalc.o` com `zigcalc-y := zigcalc_glue.o zigcalc_zig.o`.
2. Para `zigcalc_glue.o`, o Kbuild usa sua regra implícita `%.o: %.c` (gcc com as flags do kernel). Para `zigcalc_zig.o` não existe `.c`, então vale a **nossa regra explícita**, que chama o `zig`. Ela foi escrita como `cmd_zig` + `$(call if_changed,zig)` + `targets +=`. Assim, o Kbuild grava `.zigcalc_zig.o.cmd` com o comando exato, que o modpost exige, e recompila se as flags mudarem.
3. `cmd_ld_multi_m` (`scripts/Makefile.build:492-493`) une os dois com `ld -r` em `zigcalc.o`, e o **objtool** valida o objeto composto. A referência do C a `zig_executar` é resolvida aqui, **dentro** do módulo.
4. O **modpost** lê `zigcalc.o`, que tem 22 símbolos indefinidos. Um deles é `__this_module`, que o próprio `zigcalc.mod.c` vai definir. Os outros 21 (como `_copy_from_user`, `cdev_add`, `_printk` e `__x86_return_thunk`) são conferidos no `Module.symvers` do kernel. Depois o modpost gera `zigcalc.mod.c`: o `__this_module`, o `MODULE_INFO` (nome, dependências, srcversion) e a tabela `__versions` com os CRCs (`CONFIG_MODVERSIONS=y`). Ela tem 22 entradas: os 21 símbolos mais `module_layout`.
5. `zigcalc.mod.c` é compilado e ligado com `zigcalc.o` e com o `.module-common.o`, que traz o `vermagic` e o `retpoline` (`scripts/module-common.c`), em `zigcalc.ko` (`scripts/Makefile.modfinal:55`).
6. Na carga, o kernel resolve os 21 símbolos que continuam indefinidos no `.ko` (`simplify_symbols`, `kernel/module/main.c:1513`) e aplica as relocações, inclusive as do código Zig.

Neste kernel, o objeto Zig passa ainda por um passo extra (assembly → `RETHUNK` → montagem), descrito na seção 6.4.

**16. Quais dificuldades foram encontradas na integração entre Zig 0.16.0 e o kernel Linux?**

Estão detalhadas na seção 6, com as saídas reais em `docs/evidencias/02a-build-falhas-e-correcoes.txt`. Em resumo:

1. **Headers incompatíveis:** o kernel instalado (6.18.60) não tinha headers no repositório, que só oferecia os do 6.18.64.
2. **objtool recusou o objeto** (*unannotated intra-function call*): o `ReleaseSmall` do Zig faz *strip* por padrão e apagou o símbolo de uma função interna.
3. **modpost exigiu `.zigcalc_zig.o.cmd`:** a regra precisou ser reescrita no formato `if_changed`.
4. **Avisos de *naked return* em build com `MITIGATION_RETHUNK`:** o Zig 0.16 não tem equivalente a `-mfunction-return=thunk-extern`. Resolvemos reescrevendo os `ret` no assembly gerado.
5. **`make clean` falhava:** os `CONFIG_*` não são lidos durante o clean.
6. **Diferenças de API no Zig 0.16:** `standardOptimizeOption` com modo preferido troca `-Doptimize` por `-Drelease`.
7. **Garantias que existiam só no papel:** a trava do passo `RETHUNK` não falhava de verdade por causa do `set -e` do shell, e o `no_panic` não gera erro de compilação, como pensávamos. As duas foram corrigidas e testadas (seção 6.5).

Também foi preciso entender quais flags reproduzem o ambiente do kernel, já que o Zig não tem integração oficial com o Kbuild.

### 9.4 Segurança e estabilidade

**17. O que poderia acontecer se o módulo acessasse uma posição inválida de memória?**

Em ring 0 não existe "segmentation fault" que mate só o processo. Um acesso inválido gera uma exceção. Um endereço não mapeado gera *page fault*, tratado por `exc_page_fault` (`arch/x86/mm/fault.c:1483`) → `do_kern_addr_fault()` / `do_user_addr_fault()` (linhas 1134 e 1207). Um endereço não canônico gera *general protection fault*, tratado por `exc_general_protection` (`arch/x86/kernel/traps.c:792`). Os dois caminhos primeiro procuram a instrução na tabela de exceções (`fixup_exception`; no #GP, por `gp_try_fixup_and_notify`, `traps.c:762-766`) e, se não acharem, terminam em Oops. No page fault, se a instrução **não** estiver na tabela de exceções, `kernelmode_fixup_or_oops()` (linha 719) não encontra recuperação e chama `page_fault_oops()` (linha 639). O kernel imprime um **Oops** ("BUG: unable to handle page fault for address ...", registradores e *Call Trace*), marca o kernel como *tainted* (`TAINT_DIE`) e chama `oops_end()` (`arch/x86/kernel/dumpstack.c:375`). O que vem depois depende:

* com `panic_on_oops=1` (`kernel/panic.c:56`; na VM vale 0), a máquina inteira para (*kernel panic*);
* senão, a tarefa atual é morta (`make_task_dead`), mas o kernel continua num **estado inconsistente**. Se a falha ocorreu com um lock adquirido, ele nunca é liberado, e outros processos travam. Estruturas podem ficar pela metade, e o módulo normalmente não pode mais ser descarregado.

Pior que o Oops é o acesso inválido que **não** falha: gravar num endereço válido, mas errado (por exemplo, um ponteiro de usuário que aponte para memória do kernel), corrompe silenciosamente dados de outro subsistema, o que pode levar a travamentos posteriores, perda de dados ou escalada de privilégio. Por isso o módulo nunca desreferencia o ponteiro do usuário, e o código Zig não tem nenhum acesso a memória além da struct local recebida por ponteiro. Os testes 8 e 12 mostram que mesmo `NULL` e um endereço de kernel resultaram em `-EFAULT` limpo. No `dmesg` aparece só a linha de log do próprio módulo (`ponteiro de usuário inválido ... -> -EFAULT`), sem nenhum Oops ou WARNING.

**18. Qual é a diferença entre uma falha no programa cliente e uma falha no módulo?**

O **cliente** roda em ring 3, no seu próprio espaço de endereçamento. Se ele falhar (desreferenciar `NULL`, dividir por zero, entrar em *panic* do Zig), o kernel envia um sinal (`SIGSEGV`, `SIGFPE`, `SIGABRT`), **só aquele processo** termina, e o kernel libera todos os recursos dele: memória, descritores (o `close` do `/dev/zigcalc` acontece automaticamente) e locks de usuário. Nenhum outro processo é afetado, e basta executar de novo. O **módulo** roda em ring 0, **dentro do kernel**, compartilhando memória e estruturas com todo o sistema. Não existe isolamento: uma falha vira Oops ou *panic*, pode corromper dados de qualquer subsistema, travar locks usados por outros processos e exigir reinicialização (questão 17). Não existe "reiniciar só o módulo" depois de um Oops. Por isso, no projeto, toda a validação que protege o sistema fica **no kernel**: identificação do comando, cópias seguras e aritmética verificada. O cliente pode ser trocado por qualquer programa, inclusive malicioso (a `zigcalc-sonda` faz esse papel nos testes), e o módulo precisa sobreviver a ele.

**19. Por que o desenvolvimento de módulos exige cuidados adicionais?**

* **Sem rede de proteção:** como nas questões 17 e 18, um erro afeta o sistema inteiro, e não existe proteção de memória entre o módulo e o kernel.
* **Toda entrada é hostil:** qualquer processo com acesso a `/dev/zigcalc` controla `cmd` e `arg`. O módulo precisa validar tudo, e comando, tamanho, ponteiro e operandos são verificados.
* **Concorrência real:** os handlers rodam em paralelo em várias CPUs e podem ser interrompidos (preempção), então qualquer estado compartilhado precisa de sincronização (questão 20).
* **Ambiente restrito:** sem libc, sem ponto flutuante, pilha pequena (16 KB no x86_64; por isso a struct na pilha tem só 12 bytes), regras sobre dormir e alocar em contexto atômico.
* **Ciclo de vida:** é preciso liberar tudo no `exit`, na ordem certa, e desfazer o que já foi feito quando o `init` falha no meio (os `goto err_*` do `zigcalc_init`). Também é preciso impedir o descarregamento enquanto houver uso (`.owner = THIS_MODULE`). Os testes de `rmmod` verificam o nó, o major e o `lsmod`.
* **Compatibilidade:** a API interna do kernel não é estável. Precisamos de `#if LINUX_VERSION_CODE` para `class_create` (mudou no 6.4) e para o callback `devnode` (mudou no 6.2), e o módulo só carrega num kernel com a mesma configuração (vermagic) e com os mesmos CRCs para cada símbolo que ele usa (modversions). Na prática, ele precisa ser recompilado a cada atualização do kernel.
* **Segurança da plataforma:** o módulo precisa respeitar as mitigações do kernel (retpoline, return thunks, SMAP), o que, no caso do Zig, exigiu o trabalho da seção 6.4.
* **Depuração difícil:** sem depurador comum, a ferramenta é o `printk`, e cada teste arriscado pode derrubar a máquina. Por isso trabalhamos numa VM dedicada, com snapshot antes do primeiro `insmod`.

**20. O que aconteceria se dois processos solicitassem operações simultaneamente?**

O kernel do Alpine é SMP e foi compilado com preempção dinâmica (`CONFIG_PREEMPTION=y`, `CONFIG_PREEMPT_DYNAMIC=y`). O modo padrão, que é o da nossa VM, é `none`: o `dmesg` mostra `Dynamic Preempt: none`. Mesmo assim, como a VM tem 2 CPUs, duas chamadas `ioctl` de processos diferentes, ou de threads diferentes no mesmo descritor, podem executar `zigcalc_ioctl` **ao mesmo tempo**, em CPUs diferentes. Na mesma CPU, elas podem ser intercaladas quando uma delas dorme (por exemplo, numa falha de página dentro de `copy_from_user`). Com `preempt=full`, isso poderia acontecer em qualquer ponto. Não há lock nenhum no caminho do `ioctl`: `unlocked_ioctl` é chamado sem o antigo BKL (`fs/ioctl.c:51`). No nosso módulo isso é **seguro por construção**:

* cada chamada tem sua própria pilha de kernel (a da tarefa que chamou), e `struct zigcalc_req req` é uma variável local nessa pilha. Duas chamadas nunca compartilham a mesma struct;
* o código Zig não tem estado global mutável. `zig_executar` lê e escreve apenas a struct recebida, e o resultado de um processo nunca vai para outro;
* as cópias de entrada e saída usam a memória de cada processo;
* o único estado compartilhado é o contador estatístico `zigcalc_total`, que é um `atomic64_t` incrementado com `atomic64_inc`, sem condição de corrida;
* o `pr_info_ratelimited` usa a própria estrutura interna de *ratelimit*, protegida por lock.

Os testes confirmam isso: 50 processos simultâneos com operandos diferentes receberam cada um o seu resultado, e 16 threads × 20.000 `ioctl` no **mesmo** descritor fizeram 320.000 requisições sem nenhum resultado trocado. O contador final (`320061`) bate exatamente, o que mostra que não houve incremento perdido.

Se o módulo tivesse estado compartilhado, como uma variável global `ultimo_resultado` ou um buffer único, duas chamadas simultâneas poderiam se sobrescrever (*race condition*), e um processo receberia o resultado do outro. Seria preciso um `mutex`, um `spinlock` ou operações atômicas. Também haveria cuidados com o ciclo de vida: o `.owner = THIS_MODULE` garante que o `rmmod` não descarregue o código enquanto alguém tiver o arquivo aberto.

# 6. Dificuldades encontradas

As saídas reais de cada falha estão em `docs/evidencias/01-ambiente.txt` e `02a-build-falhas-e-correcoes.txt`.

## 6.1 Headers do kernel de outra versão

A VM estava no kernel 6.18.60, e o repositório do Alpine 3.24 só oferecia o `linux-virt-dev` 6.18.64. Com isso, `/lib/modules/$(uname -r)/build`, o caminho que o build de módulos externos usa, não existia. Daria para apontar o build para os headers do 6.18.64, mas o módulo resultante só carregaria no 6.18.60 se os CRCs de todos os símbolos usados fossem iguais. Com `MODVERSIONS`, o `same_magic()` ignora o número da versão no `vermagic` e compara só o resto, e quem barra a incompatibilidade são os CRCs (questão 5). Além disso, estruturas internas podem mudar entre versões. A solução segura foi atualizar o kernel para 6.18.64 (`apk add -u linux-virt`) e reiniciar.

## 6.2 objtool: "unannotated intra-function call"

No primeiro `make`, o `ld -r` funcionou, mas o objtool, que no 6.18 analisa o `zigcalc.o` já com C e Zig juntos, recusou o objeto:

```
zigcalc.o: warning: objtool: zig_executar+0x17: unannotated intra-function call
make[4]: *** [.../scripts/Makefile.build:503: zigcalc.o] Error 255
```

O `objdump` mostrou um `call` para o endereço `0xde`, logo depois do fim de `zig_executar`, onde ficava a função interna `identificar`, sem símbolo. No Zig, `-O ReleaseSmall` faz *strip* por padrão, inclusive dos símbolos locais. Sem um símbolo, o objtool via uma chamada para "dentro" de uma função, o que quebraria o *unwinder* ORC. Desligar o objtool para o objeto (`OBJECT_FILES_NON_STANDARD`) não resolve, porque a verificação acontece no objeto composto. A solução foi passar **`-fno-strip`**. Com isso, cada função Zig ganhou seu símbolo (`zigcalc.zig_executar`, `zigcalc.identificar`, `zigcalc.zig_comando_valido`).

## 6.3 modpost: arquivo `.cmd` ausente

```
./.zigcalc_zig.o.cmd: No such file or directory
make[4]: *** [.../scripts/Makefile.modpost:147: Module.symvers] Error 1
```

O Kbuild grava, para cada objeto, um `.cmd` com o comando que o gerou e as dependências. Como o módulo declara `MODULE_VERSION("1.0")`, o modpost calcula o `srcversion`, uma soma dos arquivos-fonte do módulo, com `get_src_version()` (`scripts/mod/modpost.c:1628-1631`). Para achar esses arquivos, ele abre o `.cmd` de cada objeto (`scripts/mod/sumversion.c:302-314`). Uma regra `make` comum não produz esse arquivo. A regra do Zig foi reescrita no formato nativo do Kbuild (`quiet_cmd_zig`/`cmd_zig` + `$(call if_changed,zig)` + `targets +=`), o que ainda trouxe recompilação automática quando as flags mudam.

## 6.4 Mitigação de Retbleed (return thunks)

Com o módulo funcionando e 34/34 testes aprovados, o objtool ainda avisava:

```
zigcalc.o: warning: objtool: zigcalc.zig_executar+0xba: 'naked' return found in MITIGATION_RETHUNK build
```

O kernel do Alpine é compilado com `CONFIG_MITIGATION_RETHUNK=y`: todo o C usa `-mfunction-return=thunk-extern`, então cada `ret` vira `jmp __x86_return_thunk`. O objtool lista esses pontos na seção `.return_sites`, e na carga do módulo `module_finalize()` (`arch/x86/kernel/module.c:259, 296`) chama `apply_returns()` (`arch/x86/kernel/alternative.c:1061`), que reescreve cada ponto para o *thunk* adequado ao processador (Retbleed/SRSO). O Zig 0.16.0 não tem opção equivalente, então as funções Zig terminavam em `ret` comum, fora da mitigação.

A solução foi gerar o objeto em três passos: o Zig emite **assembly** (`-femit-asm`), um passo `RETHUNK` troca cada linha `ret` por `jmp __x86_return_thunk` (a mesma instrução que o gcc emite), e o `zig cc` monta o resultado. O código continua sendo inteiramente gerado pelo Zig; só a instrução de retorno é reescrita. O passo falha de propósito se não encontrar nenhum `ret`, ou se sobrar algum depois da troca, para não esconder uma mudança no formato do compilador. Na primeira versão essa trava não funcionava (seção 6.5). Depois disso:

* os avisos sumiram;
* as três funções Zig terminam em `R_X86_64_PLT32 __x86_return_thunk`;
* a seção `.return_sites` do `zigcalc.o` tem 10 entradas, e três delas (`.text+0x2fe`, `+0x345`, `+0x36d`) são exatamente `zig_executar+0xba`, `identificar+0x1f` e `zig_comando_valido+0x23`, os pontos que o objtool apontava. Os retornos do Zig passaram a ser ajustados pelo kernel na carga, como os do C;
* a bateria continuou em 36/36.

## 6.5 Outros ajustes

* **`make clean`:** durante o clean, o `.config` do kernel não é lido, e o `Kbuild` caía num `$(error ...)` de arquitetura. O x86_64 passou a ser o padrão.
* **Zig 0.16:** `standardOptimizeOption(.{ .preferred_optimize_mode = ... })` troca a opção `-Doptimize` por `-Drelease`; voltamos ao padrão.
* **Permissão do nó:** o callback `devnode` pede 0666, mas o mdev reaplica o padrão 0660 (seção 4.5). Isso foi resolvido com uma regra no `/etc/mdev.conf`, que o `test.sh` verifica.
* **Leitura do código do kernel:** descobrimos que, no 6.18/x86_64, `copy_from_user` usa mascaramento de endereço em vez de `access_ok()`. Corrigimos os comentários do glue C e da ferramenta de teste para refletir o comportamento real (questão 11).
* **Revisão antes da entrega:** ao revisar o projeto, encontramos duas garantias que existiam só no texto.
  * **A trava do `RETHUNK` não travava.** A primeira versão era `grep -Eq ... && sed ... > $@`. O Kbuild executa os comandos com `set -e`, mas o `set -e` não interrompe quando falha um comando que não é o último de uma lista `a && b`. Se o assembly viesse sem nenhum `ret`, o passo terminava com sucesso e um arquivo antigo era reaproveitado. A versão nova apaga o arquivo antigo e usa `if ...; then exit 1; fi` explícitos, antes e depois da troca.
  * **O `no_panic` não gera erro de compilação.** Nós tínhamos escrito que ele transformava qualquer caminho de *panic* em erro de compilação. No Zig 0.16, todas as funções de `std.debug.no_panic` são `@trap()`, que gera `ud2`. A segurança do objeto vinha, na verdade, do `ReleaseSmall` e do tratamento explícito dos erros. Para a garantia passar a existir de fato, o Kbuild agora confere com `objdump` que não há `ud2` no objeto Zig.

  Testamos as duas travas provocando a falha de propósito: um assembly sem nenhum `ret` e um `@panic` no código Zig. Nos dois casos o build parou com erro e não gerou o `.ko` (`docs/evidencias/02b-travas-do-build.txt`). O código de máquina do objeto Zig ficou idêntico ao da versão testada antes (mesmo hash da seção `.text`), e a bateria foi executada de novo com o build final: 36/36.

# 7. Desafio adicional: implementação sem C

Não eliminamos a camada C, mas investigamos o que seria necessário. Um módulo é aceito pelo kernel se o `.ko` tiver:

1. **Pontos de entrada:** símbolos `init_module` e `cleanup_module`. Hoje vêm das macros `module_init`/`module_exit`, que criam *aliases* (`include/linux/module.h:131-144`). Em Zig, bastaria `export fn init_module() c_int` e `export fn cleanup_module() void`, com a seção `.init.text`/`.exit.text` via `linksection`.
2. **`__this_module` e `.modinfo`:** são gerados pelo **modpost** (`zigcalc.mod.c`), não pelo código do módulo, então continuariam vindo do Kbuild. O `MODULE_LICENSE("GPL")` é só uma string `license=GPL` na seção `.modinfo`, que o Zig consegue emitir com `linksection(".modinfo")`. Sem ela, o kernel recusa os símbolos `EXPORT_SYMBOL_GPL` e marca o kernel como *tainted*.
3. **`struct file_operations` e as demais estruturas:** o código Zig precisaria declarar `extern struct` com **o mesmo layout** do kernel em uso. O problema é que o layout depende do `.config`: campos condicionais, `CONFIG_RANDSTRUCT`, que embaralha a ordem dos campos (desligado neste kernel, `RANDSTRUCT_NONE`), e mudanças entre versões. Isso exigiria gerar as declarações a partir dos headers exatos, com `translate-c`, ou mantê-las à mão para cada kernel.
4. **Funções que não existem como símbolo:** grande parte da API é `static inline` ou macro. `copy_from_user`, `pr_info`, `THIS_MODULE`, `current`, `MAJOR()`/`MKDEV()` e os `#if LINUX_VERSION_CODE` não podem ser chamados do Zig. Seria preciso reimplementar em Zig o que essas macros expandem, chamando os símbolos realmente exportados (`_copy_from_user`, `_printk`, `const_current_task`, que estão entre os 21 símbolos importados pelo nosso `.ko`) e reproduzindo os detalhes, como `check_copy_size` e o formato de `KERN_INFO`.
5. **`translate-c` dos headers do kernel:** eles usam extensões do GCC (`asm goto`, `__attribute__((section))`, `__builtin_*`, `typeof`), assembly inline específico e macros complexas, que o `translate-c` do Zig 0.16 não traduz completamente.
6. **Convenções do ambiente:** retpolines, return thunks (seção 6.4), IBT (`CONFIG_X86_KERNEL_IBT=y`, que exige `endbr64` no início de funções chamadas por ponteiro, como `unlocked_ioctl`, instrução que o compilador Zig teria de emitir para essas funções; no nosso módulo elas são C, e as funções Zig só são chamadas diretamente), CFI, *stack protector* compatível (`__stack_chk_guard` do kernel) e ORC.
7. **Kbuild:** o Kbuild continuaria sendo necessário para o modpost, a `__versions` (CRCs do `MODVERSIONS`) e o `vermagic`. Seria um módulo composto só de objetos Zig, mais o `.mod.c` gerado.

**Conclusão do desafio:** é **viável em princípio**. Não há nada no formato `.ko` que exija C, e projetos como o suporte a Rust no kernel mostram o caminho. Mas isso exige reproduzir, numa linguagem sem integração oficial, uma grande parte da infraestrutura que hoje o compilador C e os headers fornecem "de graça". As partes frágeis seriam o **layout das structs** e as **funções inline/macros**. O Rust-for-Linux resolve isso com `bindgen` sobre os headers configurados, uma camada de *helpers* em C para as funções inline e opções de compilador mantidas junto com o kernel. A nossa camada C mínima é, na prática, a versão pequena dessa mesma solução.

# 8. Conclusões

O projeto mostrou, na prática, que o kernel Linux pode ganhar uma funcionalidade nova, acessível a qualquer processo, **sem nenhuma syscall nova e sem alterar o código-fonte do kernel**. Bastaram um módulo carregável, um dispositivo de caractere e o despacho por ponteiro de função que o VFS já oferece em `file_operations.unlocked_ioctl`. O `strace` deixa isso claro: o processo só vê `openat`, `ioctl` e `close`, e tudo o que acontece entre `sys_ioctl` e o código Zig é chamada de função comum em ring 0.

Do ponto de vista de Zig, o resultado é que a linguagem **é utilizável dentro do kernel** para a lógica do módulo, desde que se respeitem as regras do ambiente. Os recursos de Zig foram úteis justamente para a segurança: aritmética com overflow explícito, `extern struct` com verificação de layout em tempo de compilação, `no_panic` reduzindo o handler de panic a uma única instrução (e o build conferindo que nenhuma sobrou no objeto), e testes unitários das mesmas funções fora do kernel. O custo esteve na **integração com o Kbuild**: o Zig não tem suporte oficial, e cada exigência do kernel (formato do `.cmd`, símbolos para o objtool, return thunks, flags de código) precisou ser descoberta e reproduzida manualmente. As falhas reais que encontramos, e a investigação do objtool e do `.return_sites`, foram a parte que mais ensinou sobre como o kernel valida e carrega código de terceiros.

Também ficou claro o peso da fronteira entre os espaços de endereçamento. A parte mais importante do módulo para a estabilidade não é a matemática: é nunca confiar no que vem do processo. Isso significa validar o comando antes de qualquer acesso, copiar com `copy_from_user`/`copy_to_user` (que, como vimos no código 6.18, mascaram ou verificam o endereço e recuperam falhas pela tabela de exceções) e não ter estado compartilhado. Com isso, 36 testes, incluindo ponteiros nulos e do kernel, comandos forjados e 320.000 requisições concorrentes, passaram sem nenhuma mensagem de falha no `dmesg`.

# 9. Referências

* Código-fonte do Linux, árvore *stable*, tag `v6.18.64`: <https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git/tree/?h=v6.18.64>. Arquivos citados:
  * VFS e syscalls: `fs/ioctl.c`, `fs/char_dev.c`, `fs/open.c`, `fs/namei.c`, `fs/inode.c`, `fs/file.c`, `include/linux/fs.h`;
  * cópia usuário/kernel: `include/linux/uaccess.h`, `lib/usercopy.c`, `arch/x86/include/asm/uaccess_64.h`, `arch/x86/lib/copy_user_64.S`;
  * exceções e falhas: `arch/x86/mm/extable.c`, `arch/x86/mm/fault.c`, `arch/x86/kernel/dumpstack.c`, `kernel/panic.c`;
  * entrada de syscall: `arch/x86/entry/entry_64.S`, `arch/x86/entry/syscall_64.c`, `arch/x86/entry/syscalls/syscall_64.tbl`;
  * números de ioctl e errno: `include/uapi/asm-generic/ioctl.h`, `include/uapi/asm-generic/errno-base.h`;
  * módulos: `kernel/module/main.c`, `arch/x86/kernel/module.c`, `arch/x86/kernel/alternative.c`, `include/linux/module.h`, `include/linux/init.h`;
  * dispositivos e log: `drivers/base/core.c`, `drivers/base/devtmpfs.c`, `lib/kobject_uevent.c`, `kernel/printk/printk.c`.
* Documentação do kernel Linux: "Building External Modules" (`Documentation/kbuild/modules.rst`), "ioctl based interfaces" (`Documentation/driver-api/ioctl.rst`) e "Ioctl Numbers" (`Documentation/userspace-api/ioctl/ioctl-number.rst`). <https://docs.kernel.org/>
* Manual do Linux: `ioctl(2)`, `syscall(2)`, `init_module(2)`, `strace(1)`. <https://man7.org/linux/man-pages/>
* Documentação do Zig 0.16.0 (*Language Reference*: `export`, `extern struct`, builtins `@addWithOverflow`/`@subWithOverflow`/`@mulWithOverflow`/`@divTrunc`, alvos *freestanding*) e código da biblioteca padrão (`std.os.linux.IOCTL`, `std.os.linux.E`, `std.debug.no_panic`). <https://ziglang.org/documentation/0.16.0/>
* Alpine Linux Wiki e repositório de pacotes (`linux-virt`, `linux-virt-dev`, `zig`, `busybox` mdev). <https://wiki.alpinelinux.org/>, <https://pkgs.alpinelinux.org/>
* Documentação do strace. <https://strace.io/>

**Observação sobre o número mágico.** O arquivo `ioctl-number.rst` registra o tipo `'z'` em uso por outros drivers (linhas 312-316: placas CAN e `zcrypt` do s390), com a marcação *conflict!*. Para um módulo fora da árvore oficial isso não causa problema funcional: o comando só chega ao nosso driver pelo descritor de `/dev/zigcalc`, e o tamanho da struct embutido no número reduz ainda mais o risco de confusão. Para inclusão no kernel oficial, porém, seria necessário escolher e registrar um tipo livre nesse arquivo.

# Apêndice A. Evidências e prints

Todas as saídas abaixo são reais. Foram capturadas na VM Alpine `zig-kernel` (Alpine 3.24.3, kernel `6.18.64-0-virt`, Zig 0.16.0) em 21 e 22/11/2026. Os caminhos são relativos à pasta `zig-kernel-ioctl/` do repositório.

## A.1 Saídas dos comandos (`docs/evidencias/`)

| Arquivo | Conteúdo | Seção |
|----------------------------------|------------------------------------------------------------------|------------|
| `01-ambiente.txt` | Versões das ferramentas; o kernel 6.18.60 sem headers e a atualização para o 6.18.64 | 6.1 |
| `02-build-modulo.txt` | Build final: C pelo gcc, Zig → assembly → rethunk → objeto, `ld -r`, modpost, símbolos no `.ko` e `.return_sites` | 3.5; questões 13 a 15 |
| `02a-build-falhas-e-correcoes.txt` | Falhas reais de integração entre Zig e Kbuild (objtool, modpost, `make clean`, Retbleed, trava do RETHUNK) e as correções | 6; questão 16 |
| `02b-travas-do-build.txt` | As travas do Kbuild testadas com falha provocada: assembly sem `ret` e `@panic` no Zig (`ud2`) | 3.3; 6.5 |
| `03-build-cliente-e-testes-unitarios.txt` | Build do cliente e `zig build test` com 10/10 (Etapa 2) | 4.1 |
| `04-etapa6-carregamento.txt` | `insmod`, `lsmod`, `modinfo`, `/dev/zigcalc`, `/proc/devices`, `/sys/class` e `dmesg` (Etapa 6) | 4.2 |
| `05-investigacao-dev-mdev.txt` | devtmpfs, hotplug `/sbin/mdev` e `/etc/mdev.conf`: por que o nó saiu com modo 0660 | 4.5 |
| `05b-regra-mdev.txt` | Regra `zigcalc root:root 0666` e o cliente rodando como `aline` e como `nobody` | 4.5 |
| `06-etapa7-cliente-e-strace.txt` | Exemplos do enunciado, casos de erro e `strace` (`openat` → `ioctl` → `close`) (Etapa 7) | 4.3 |
| `teste-20261122-113307/` | **Execução final** do `tests/test.sh`, com o `.ko` da entrega (travas do Kbuild e nomes completos no `MODULE_AUTHOR`): 36/36, com saída, `dmesg`, `strace` e `modinfo` | 4.1; 6.5 |
| `teste-20261122-111237/` | Primeira execução com as travas do Kbuild: 36/36. A única diferença para a final é o texto do `MODULE_AUTHOR` | 6.5 |
| `teste-20261121-133822/` | Execução do print da seção 4.1: 36/36. O código de máquina do objeto Zig é o mesmo da execução final, e no C só mudaram comentários | 4.1 |
| `teste-20261121-132525/` | Primeira execução com o rethunk e a regra do mdev: 36/36 | 4.1 |
| `teste-20261121-131754/` | Execução anterior ao rethunk e à regra do mdev: 34/34 (ainda sem os testes de permissão) | 4.1 |

**Observação sobre os arquivos 04 e 06.** Eles foram capturados com o build anterior ao passo de rethunk (seção 6.4) e antes da regra do mdev (seção 4.5). Por isso, no `06`, o usuário `aline` recebe `Erro: sem permissão para abrir /dev/zigcalc` (código de saída 3): naquele momento o nó ainda tinha modo 0660, e os outros comandos foram executados como root. Nos prints da seção 4.2, capturados depois da regra, o mesmo usuário roda o cliente normalmente. As operações se comportam igual na versão final (resultados, códigos de erro e `strace`), o que é confirmado pela execução final do `tests/test.sh`.

## A.2 Prints (`docs/prints/`)

São capturas reais do terminal (SSH na VM), tiradas pelo grupo e reproduzidas no corpo do relatório.

| Arquivo | Mostra | Seção |
|--------------------------|------------------------------------------------------------------------------|----------|
| `01-carregamento.png` | `insmod` (sucesso silencioso), `lsmod` e `/dev/zigcalc` com `crw-rw-rw-`, major 245 e minor 0 | 4.2 |
| `02-operacoes.png` | As quatro operações, divisão por zero e transbordamento, executadas por um usuário comum | 4.2 |
| `03-strace.png` | `openat` → descritor 3 → <code>ioctl(3, _IOC(_IOC_READ&#124;_IOC_WRITE, 0x7a, 0x1, 0xc), \.\.\.) = 0</code> → `close(3)` | 4.3 |
| `04-dmesg.png` | Log do módulo: PID, comando, operandos e resultado ou erro (-33 = EDOM, -34 = ERANGE) | 4.4 |
| `05-test-sh.png` | Final do `tests/test.sh`: `strace`, `rmmod`, `dmesg` e resumo 36/36 | 4.1 |
