//! zigcalc.zig — lógica do módulo zigcalc, executada em espaço de kernel.
//!
//! Este arquivo é compilado com `zig build-obj` para um objeto freestanding
//! (sem libc, sem sistema operacional, sem biblioteca de runtime) e linkado
//! dentro do zigcalc.ko pelo Kbuild, junto com zigcalc_glue.c.
//!
//! Divisão de responsabilidades:
//!   * Zig (aqui): identificar o comando, validar operandos, calcular com
//!     verificação de transbordamento e traduzir cada erro para um errno.
//!   * C (zigcalc_glue.c): registrar o dispositivo de caractere, receber o
//!     ioctl e copiar dados entre espaço de usuário e kernel.
//!
//! O código Zig nunca recebe ponteiros de usuário: só a cópia da struct que o
//! glue C já trouxe para a pilha do kernel com copy_from_user().
//!
//! Restrições por estar no kernel:
//!   * nada de alocação, E/S, threads ou qualquer coisa do std que dependa do SO;
//!   * nenhum estado global mutável: cada chamada só usa seus argumentos, então
//!     vários processos podem chamar ao mesmo tempo sem locks;
//!   * nenhum caminho de panic (ver `panic` abaixo).

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("zigcalc_abi.zig");

pub const Req = abi.Req;
pub const Op = abi.Op;

/// Dentro do kernel não existe para onde um panic do Zig "ir": não há stderr,
/// nem processo para abortar. O handler padrão depende de stderr e de DWARF;
/// `no_panic` o troca por `@trap()`. Atenção: isso NÃO é um erro de compilação.
/// Uma verificação de segurança que sobrasse viraria a instrução `ud2`, que no
/// kernel é um Oops. Por isso: -O ReleaseSmall (sem verificações implícitas),
/// todos os erros tratados explicitamente no código, e o Kbuild recusa o objeto
/// se encontrar algum `ud2` nele. Nos testes em espaço de usuário usamos o
/// handler padrão, para os testes poderem falhar.
pub const panic = if (builtin.os.tag == .freestanding)
    std.debug.no_panic
else
    std.debug.FullPanic(std.debug.defaultPanic);

/// Erros possíveis de um cálculo.
pub const ErroCalculo = error{
    /// Divisor igual a zero.
    DivisaoPorZero,
    /// O resultado exato não cabe em i32.
    Transbordamento,
};

// ---------------------------------------------------------------------------
// Operações matemáticas
// ---------------------------------------------------------------------------
//
// Em Zig, `a + b` em i32 com transbordamento é comportamento ilegal: em Debug
// e ReleaseSafe vira panic; em ReleaseFast/ReleaseSmall é indefinido. Os dois
// são inaceitáveis no kernel. Por isso usamos os builtins @addWithOverflow,
// @subWithOverflow e @mulWithOverflow, que devolvem uma tupla
// { resultado truncado, bit de overflow } e nunca entram em panic.

pub fn soma(a: i32, b: i32) ErroCalculo!i32 {
    const r = @addWithOverflow(a, b);
    if (r[1] != 0) return error.Transbordamento;
    return r[0];
}

pub fn sub(a: i32, b: i32) ErroCalculo!i32 {
    const r = @subWithOverflow(a, b);
    if (r[1] != 0) return error.Transbordamento;
    return r[0];
}

pub fn mult(a: i32, b: i32) ErroCalculo!i32 {
    const r = @mulWithOverflow(a, b);
    if (r[1] != 0) return error.Transbordamento;
    return r[0];
}

/// Quociente inteiro truncado em direção a zero (mesma semântica do `/` do C).
pub fn div(a: i32, b: i32) ErroCalculo!i32 {
    if (b == 0) return error.DivisaoPorZero;
    // Único caso de transbordamento na divisão: -2147483648 / -1 = 2147483648,
    // que não cabe em i32. Em x86 a instrução idiv geraria uma exceção #DE
    // (divide error) dentro do kernel, então o caso é barrado antes.
    if (a == std.math.minInt(i32) and b == -1) return error.Transbordamento;
    return @divTrunc(a, b);
}

/// Executa a operação `op` sobre `a` e `b`.
pub fn calcular(op: Op, a: i32, b: i32) ErroCalculo!i32 {
    return switch (op) {
        .soma => soma(a, b),
        .sub => sub(a, b),
        .mult => mult(a, b),
        .div => div(a, b),
    };
}

// ---------------------------------------------------------------------------
// Identificação do comando
// ---------------------------------------------------------------------------

/// Traduz o número de comando recebido pelo unlocked_ioctl para uma operação.
/// O número inclui tipo ('z'), nr, direção (_IOWR) e tamanho da struct, então
/// um comando com qualquer um desses campos diferente é rejeitado.
pub fn identificar(cmd: u32) ?Op {
    inline for (comptime std.enums.values(Op)) |op| {
        if (cmd == comptime abi.comando(op)) return op;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tradução de erros para errno
// ---------------------------------------------------------------------------
//
// O kernel informa erros devolvendo -errno. Os valores vêm de
// std.os.linux.E, que segue include/uapi/asm-generic/errno-base.h para a
// arquitetura alvo (e as variantes de mips/sparc/alpha).

const E = std.os.linux.E;

fn negErrno(e: E) c_int {
    return -@as(c_int, @intCast(@intFromEnum(e)));
}

pub fn errnoDe(err: ErroCalculo) c_int {
    return switch (err) {
        error.DivisaoPorZero => negErrno(.DOM), // -EDOM
        error.Transbordamento => negErrno(.RANGE), // -ERANGE
    };
}

// ---------------------------------------------------------------------------
// Interface com o glue C (ABI C)
// ---------------------------------------------------------------------------
//
// `export` gera um símbolo global com o nome exato e a convenção de chamada
// do C (callconv(.c)), que o compilador C consegue chamar. Os tipos usados na
// fronteira são todos da ABI C: c_uint, c_int e um ponteiro para extern struct.

/// Devolve 1 se `cmd` é um comando do zigcalc, 0 caso contrário.
/// O glue chama isto ANTES de copy_from_user, para responder -ENOTTY sem
/// tocar na memória do processo.
export fn zig_comando_valido(cmd: c_uint) c_int {
    return @intFromBool(identificar(cmd) != null);
}

/// Executa o comando sobre a struct já copiada para o kernel.
/// Em caso de sucesso grava `req.resultado` e devolve 0; em caso de erro
/// devolve -errno e não altera `req`.
export fn zig_executar(cmd: c_uint, req: *Req) c_int {
    const op = identificar(cmd) orelse return negErrno(.NOTTY);
    req.resultado = calcular(op, req.a, req.b) catch |err| return errnoDe(err);
    return 0;
}

// ---------------------------------------------------------------------------
// Testes (rodam fora do kernel: `zig build test`)
// ---------------------------------------------------------------------------

const testing = std.testing;
const max = std.math.maxInt(i32);
const min = std.math.minInt(i32);

test "operações básicas" {
    try testing.expectEqual(@as(i32, 30), try soma(10, 20));
    try testing.expectEqual(@as(i32, 35), try sub(50, 15));
    try testing.expectEqual(@as(i32, 56), try mult(7, 8));
    try testing.expectEqual(@as(i32, 25), try div(100, 4));
}

test "sinais e truncamento da divisão" {
    try testing.expectEqual(@as(i32, -10), try soma(-30, 20));
    try testing.expectEqual(@as(i32, -12), try mult(-3, 4));
    try testing.expectEqual(@as(i32, 12), try mult(-3, -4));
    try testing.expectEqual(@as(i32, -3), try div(-7, 2)); // trunca para zero, como C
    try testing.expectEqual(@as(i32, -3), try div(7, -2));
    try testing.expectEqual(@as(i32, 3), try div(-7, -2));
    try testing.expectEqual(@as(i32, 0), try div(3, 5));
}

test "limites que ainda cabem em i32" {
    try testing.expectEqual(@as(i32, max), try soma(max, 0));
    try testing.expectEqual(@as(i32, min), try soma(min, 0));
    try testing.expectEqual(@as(i32, -1), try soma(max, min));
    try testing.expectEqual(@as(i32, min), try sub(-1, max));
    try testing.expectEqual(@as(i32, min), try mult(min, 1));
    try testing.expectEqual(@as(i32, -max), try mult(max, -1));
    try testing.expectEqual(@as(i32, min), try div(min, 1));
    try testing.expectEqual(@as(i32, -max), try div(max, -1));
}

test "transbordamento" {
    try testing.expectError(error.Transbordamento, soma(max, 1));
    try testing.expectError(error.Transbordamento, soma(min, -1));
    try testing.expectError(error.Transbordamento, sub(min, 1));
    try testing.expectError(error.Transbordamento, sub(max, -1));
    try testing.expectError(error.Transbordamento, sub(0, min));
    try testing.expectError(error.Transbordamento, mult(65536, 65536));
    try testing.expectError(error.Transbordamento, mult(min, -1));
    try testing.expectError(error.Transbordamento, div(min, -1));
}

test "divisão por zero" {
    try testing.expectError(error.DivisaoPorZero, div(10, 0));
    try testing.expectError(error.DivisaoPorZero, div(0, 0));
    try testing.expectError(error.DivisaoPorZero, div(min, 0));
}

test "identificação de comandos" {
    try testing.expectEqual(Op.soma, identificar(abi.comando(.soma)).?);
    try testing.expectEqual(Op.div, identificar(abi.comando(.div)).?);
    try testing.expectEqual(@as(?Op, null), identificar(0));
    try testing.expectEqual(@as(?Op, null), identificar(abi.comando(.div) + 1)); // nr 5
    // Mesmo tipo e nr, mas tamanho de struct diferente: rejeitado.
    const outro = std.os.linux.IOCTL.IOWR(abi.magic, 1, extern struct { a: i32, b: i32 });
    try testing.expectEqual(@as(?Op, null), identificar(outro));
}

test "interface exportada para o C" {
    var req: Req = .{ .a = 7, .b = 8, .resultado = 0 };
    try testing.expectEqual(@as(c_int, 1), zig_comando_valido(abi.comando(.mult)));
    try testing.expectEqual(@as(c_int, 0), zig_comando_valido(0xdeadbeef));
    try testing.expectEqual(@as(c_int, 0), zig_executar(abi.comando(.mult), &req));
    try testing.expectEqual(@as(i32, 56), req.resultado);

    req = .{ .a = 10, .b = 0, .resultado = 99 };
    try testing.expectEqual(negErrno(.DOM), zig_executar(abi.comando(.div), &req));
    try testing.expectEqual(@as(i32, 99), req.resultado); // erro não altera a struct

    req = .{ .a = max, .b = 1, .resultado = 0 };
    try testing.expectEqual(negErrno(.RANGE), zig_executar(abi.comando(.soma), &req));

    try testing.expectEqual(negErrno(.NOTTY), zig_executar(0x1234, &req));
}

test "valores de errno (asm-generic, x86_64/arm64)" {
    if (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64) {
        try testing.expectEqual(@as(c_int, -25), negErrno(.NOTTY));
        try testing.expectEqual(@as(c_int, -14), negErrno(.FAULT));
        try testing.expectEqual(@as(c_int, -33), negErrno(.DOM));
        try testing.expectEqual(@as(c_int, -34), negErrno(.RANGE));
    }
}

test {
    _ = abi;
}
