//! Contrato binário do /dev/zigcalc, em Zig.
//!
//! Espelha kernel/zigcalc_ioctl.h. É importado por:
//!   * kernel/zigcalc.zig (código que roda dentro do kernel);
//!   * client/main.zig e tests/sonda.zig (programas em espaço de usuário).
//!
//! Aqui só há definições (struct e números de comando), nenhuma operação
//! matemática: o cliente não tem acesso aos cálculos.

const std = @import("std");

/// Mesmo layout de `struct zigcalc_req` em C. `extern struct` garante a ordem
/// dos campos e o alinhamento da ABI C (sem reordenação feita pelo Zig).
pub const Req = extern struct {
    a: i32,
    b: i32,
    resultado: i32,
};

comptime {
    // Qualquer divergência com o header C quebra a compilação.
    std.debug.assert(@sizeOf(Req) == 12);
    std.debug.assert(@alignOf(Req) == 4);
    std.debug.assert(@offsetOf(Req, "a") == 0);
    std.debug.assert(@offsetOf(Req, "b") == 4);
    std.debug.assert(@offsetOf(Req, "resultado") == 8);
}

/// ZIGCALC_MAGIC no header C.
pub const magic: u8 = 'z';

/// Operações e seus números (o "nr" do _IOWR).
pub const Op = enum(u8) {
    soma = 1,
    sub = 2,
    mult = 3,
    div = 4,
};

/// Equivalente a `_IOWR(ZIGCALC_MAGIC, nr, struct zigcalc_req)`.
/// Usa a codificação de std.os.linux.IOCTL, que segue include/uapi/asm-generic/ioctl.h
/// (e as variantes de mips/powerpc/sparc).
pub fn comando(op: Op) u32 {
    return std.os.linux.IOCTL.IOWR(magic, @intFromEnum(op), Req);
}

test "números de comando iguais aos do _IOWR em C (x86_64/arm64)" {
    // _IOWR('z', 1, 12 bytes) = dir(3)<<30 | size(12)<<16 | 'z'(0x7a)<<8 | 1
    if (@import("builtin").cpu.arch == .x86_64 or @import("builtin").cpu.arch == .aarch64) {
        try std.testing.expectEqual(@as(u32, 0xC00C7A01), comando(.soma));
        try std.testing.expectEqual(@as(u32, 0xC00C7A02), comando(.sub));
        try std.testing.expectEqual(@as(u32, 0xC00C7A03), comando(.mult));
        try std.testing.expectEqual(@as(u32, 0xC00C7A04), comando(.div));
    }
}
