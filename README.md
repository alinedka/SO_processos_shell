# zigsh — Shell básico em Linux com Zig 0.16

Trabalho prático de Sistemas Operacionais: um interpretador de comandos
minimalista que demonstra criação e espera de processos, execução em primeiro
e segundo plano, redirecionamento de descritores de E/S e comunicação entre
processos por *pipes*.

Todo o código está em [`src/main.zig`](src/main.zig). As seções estão marcadas
com os mesmos números dos `TODO`s do esqueleto do enunciado.

📄 **Relatório do trabalho, com os testes e prints:** [`docs/RELATORIO.md`](docs/RELATORIO.md)

## Como compilar e executar (Linux)

Requer Zig **0.16.x**.

```sh
zig build                 # gera zig-out/bin/zigsh
./zig-out/bin/zigsh       # ou: zig build run
zig build test            # testes unitários do tokenizador/parser
tests/run_tests.sh        # roteiro de testes A–F + extras (automático)
```

Para gerar o binário Linux a partir de outra máquina:
`zig build -Dtarget=x86_64-linux -Doptimize=ReleaseSafe`.

## Requisitos atendidos

| Req. | O que faz | Onde |
|------|-----------|------|
| 1 — REPL e prompt | Prompt `zigsh [<cwd>]> ` com `std.process.currentPath`; lê até `\n`; Ctrl+D (EOF) encerra imprimindo `exit` | `Shell.printPrompt`, `run` |
| 2 — Parsing | Separa por espaço e reconhece `>`, `2>`, `<`, `|` e `&` (no final) | `tokenize`, `parse` |
| 3 — Built-ins | `cd`, `pwd`, `help`, `exit [código]` rodam no próprio processo, sem `fork` | `Shell.runBuiltin` e `builtin*` |
| 4 — Comandos externos | `std.process.spawn` → `std.process.Child`; espera com `child.wait()` | `Shell.runExternal` |
| 5 — Redirecionamento | Arquivos abertos com `std.Io.Dir.cwd()` e entregues ao filho como `.file` em `stdin`/`stdout`/`stderr` | `Shell.runExternal`, `openInput`, `createOutput` |
| 6 — Segundo plano | `&` → `spawn` sem `wait`, mensagem `[Processo disparado em segundo plano]`, volta ao prompt | `Shell.runExternal` (TODO 8) |
| 7 — Pipeline | `stdout = .pipe` no estágio *i*; a ponta de leitura vira o `stdin` do estágio *i+1*; espera todos | `Shell.runExternal` (TODO 7) |

### Extras

- Pipelines com qualquer número de estágios (`a | b | c`).
- Aspas: `'...'` é literal; `"..."` aceita `\"`, `\\`, `\n` e `\t`; `\x` escapa um caractere; `#` inicia comentário.
- Operadores colados também funcionam: `ls>saida.txt`, `cmd 2>err.log`.
- `cd` sem argumento ou com `~` vai para `$HOME`, `cd ~/x` também funciona, e `cd -` volta ao diretório anterior.
- `jobs` lista os jobs em segundo plano. Jobs que terminam são coletados com `waitpid(WNOHANG)` (sem processos zumbis) e anunciados antes do próximo prompt: `[1]+ Concluído (código 0)    /bin/sleep 5`.
- Os jobs em segundo plano ganham um grupo de processos próprio (`setpgid`), então o Ctrl+C do terminal não os mata.
- Ctrl+C não fecha o shell: ele só pula de linha e mostra o prompt de novo. Um comando em primeiro plano continua sendo interrompido normalmente.
- Os comandos internos também aceitam redirecionamento: `pwd > dir.txt`.
- Códigos de saída no estilo do sh: 127 para comando não encontrado, 126 para sem permissão, 128+N para processo morto pelo sinal N, e 2 para erro de sintaxe. `exit` sem argumento usa o código do último comando.
- Mensagens de erro claras: comando não encontrado, arquivo inexistente, aspas não fechadas, `|` sem comando, `&` fora do final da linha.

## Decisões de projeto

**API do Zig 0.16.** O esqueleto do enunciado usa nomes de versões anteriores
que não existem mais na 0.16.0. O código usa os equivalentes atuais:

| Esqueleto | Zig 0.16 (usado) |
|-----------|------------------|
| `std.io.getStdIn().reader()` | `std.Io.File.stdin().readerStreaming(io, &buf)` |
| `std.io.getStdOut().writer()` | `std.Io.File.stdout().writerStreaming(io, &buf)` |
| `std.ArrayList(T).init(alloc)` | `std.ArrayList(T) = .empty` + `append(alloc, x)` |
| `GeneralPurposeAllocator` | `init.gpa` da *Juicy Main* (detecta vazamentos em Debug) |
| `std.process.changeCurDir()` | `std.process.setCurrentPath(io, path)` |
| `getCwd` | `std.process.currentPath(io, &buf)` |
| `std.fs.cwd()` | `std.Io.Dir.cwd()` |
| `child.stdout_behavior = .Pipe` | `std.process.spawn(io, .{ .stdout = .pipe, ... })` |

**Pipeline sem cópia pelo shell.** O shell não lê a saída do primeiro
processo para depois escrevê-la no segundo. A ponta de leitura do pipe criado
para o estágio *i* (`.pipe`) é entregue diretamente como `stdin` do estágio
*i+1* (`.file`). No Linux isso vira um `dup2` no filho, e os dados vão de um
processo ao outro direto pelo kernel. Assim os estágios rodam de fato em
paralelo e não há risco de *deadlock* com pipes cheios. Logo depois de criar
cada estágio, o pai fecha sua cópia da ponta de leitura. Sem isso, em
`yes | head -1` o `yes` nunca receberia `SIGPIPE`.

**Redirecionamentos antes do `spawn`.** Todos os arquivos são abertos antes
de criar qualquer processo. Se um deles falhar (ex.: `< nao_existe.txt`),
nada é executado, como no bash. Um redirecionamento explícito tem prioridade
sobre o pipe.

**Por que `\n` dentro de aspas duplas.** O Teste F espera que
`/bin/echo "Linha 1\nLinha 2\nAlvo 123" | /bin/grep "Alvo"` imprima só
`Alvo 123`. O `/bin/echo` do GNU não interpreta `\n` sem `-e`, então o zigsh
converte `\n` em quebra de linha dentro de aspas duplas. Dentro de aspas
simples, `\n` continua literal.

**Built-ins em pipeline.** `cd`, `exit` etc. alteram o estado do próprio
shell, então não fazem sentido em um processo filho. Por isso o zigsh recusa
built-ins dentro de pipelines e mostra uma mensagem explicativa.

## Roteiro de testes (enunciado)

O script [`tests/run_tests.sh`](tests/run_tests.sh) executa automaticamente os
testes abaixo e vários casos extras, e mostra `[OK]`/`[FALHA]` para cada um.
Saídas esperadas:

```text
zigsh [/home/aluno]> pwd
/home/aluno
zigsh [/home/aluno]> cd /tmp
zigsh [/tmp]> pwd
/tmp
zigsh [/tmp]> help
zigsh — shell minimalista em Zig
...
zigsh [/tmp]> exit 0

zigsh [/tmp]> /bin/echo "Teste de criacao de arquivo pelo shell zigsh" > saida.txt
zigsh [/tmp]> /bin/cat saida.txt
Teste de criacao de arquivo pelo shell zigsh

zigsh [/tmp]> /bin/ls /caminho_inexistente 2> erros.log
zigsh [/tmp]> /bin/cat erros.log
/bin/ls: cannot access '/caminho_inexistente': No such file or directory

zigsh [/tmp]> /bin/grep "Teste" < saida.txt
Teste de criacao de arquivo pelo shell zigsh

zigsh [/tmp]> /bin/sleep 5 &
[Processo disparado em segundo plano] [1] 12345
zigsh [/tmp]> pwd
/tmp
   (... ao terminar, antes de um prompt: [1]+ Concluído (código 0)    /bin/sleep 5)

zigsh [/tmp]> /bin/echo "Linha 1\nLinha 2\nAlvo 123" | /bin/grep "Alvo"
Alvo 123
```

(O PID e o idioma das mensagens do `ls` variam conforme o sistema.)

## Limitações conhecidas

- Não há expansão de variáveis (`$HOME`), *globs* (`*.txt`), `>>`, `&&`/`||`,
  `;` nem controle de jobs interativo (`fg`/`bg`/Ctrl+Z).
- O alvo é Linux. O código também compila para Windows, mas lá os pipelines
  falham (a implementação Windows da biblioteca padrão do Zig 0.16 não
  consegue reabrir a ponta de um pipe passada como `.file`) e não há
  tratamento de Ctrl+C.
