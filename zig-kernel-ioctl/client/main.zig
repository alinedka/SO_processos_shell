//! zigcalc — cliente em espaço de usuário do módulo /dev/zigcalc.
//!
//! Uso: zigcalc <soma|sub|mult|div> <a> <b>
//!
//! O cliente NÃO calcula nada. Ele:
//!   1. interpreta a linha de comando;
//!   2. abre /dev/zigcalc               (syscall openat);
//!   3. preenche a struct { a, b, resultado } e chama ioctl(fd, cmd, &req);
//!   4. mostra o resultado devolvido pelo kernel, ou traduz o errno;
//!   5. fecha o descritor                (syscall close).
//!
//! As chamadas usam std.os.linux diretamente (syscalls cruas, sem libc), então
//! o `strace -e trace=openat,ioctl,close` mostra exatamente esses três passos.

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("zigcalc_abi");

const linux = std.os.linux;
const Io = std.Io;

const caminho_dispositivo = "/dev/zigcalc";

comptime {
    if (builtin.os.tag != .linux) @compileError("o cliente zigcalc só roda em Linux");
}

/// Códigos de saída do processo.
const Saida = enum(u8) {
    ok = 0,
    erro_operacao = 1, // o kernel recusou a operação (div/0, overflow, ...)
    erro_uso = 2, // argumentos inválidos
    erro_dispositivo = 3, // não foi possível abrir /dev/zigcalc
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    var out_buf: [256]u8 = undefined;
    var out_w = Io.File.stdout().writerStreaming(io, &out_buf);
    var err_buf: [512]u8 = undefined;
    var err_w = Io.File.stderr().writerStreaming(io, &err_buf);

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const saida = executar(args, &out_w.interface, &err_w.interface);

    out_w.interface.flush() catch {};
    err_w.interface.flush() catch {};
    std.process.exit(@intFromEnum(saida));
}

fn executar(args: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) Saida {
    if (args.len != 4) {
        uso(err);
        return .erro_uso;
    }

    const op = std.meta.stringToEnum(abi.Op, args[1]) orelse {
        err.print("Erro: operação desconhecida '{s}'\n", .{args[1]}) catch {};
        uso(err);
        return .erro_uso;
    };
    const a = lerOperando(args[2], err) orelse return .erro_uso;
    const b = lerOperando(args[3], err) orelse return .erro_uso;

    // --- openat ---
    const rc_open = linux.openat(linux.AT.FDCWD, caminho_dispositivo, .{
        .ACCMODE = .RDWR,
        .CLOEXEC = true,
    }, 0);
    switch (linux.errno(rc_open)) {
        .SUCCESS => {},
        .NOENT, .NXIO, .NODEV => {
            err.print("Erro: {s} não existe (o módulo zigcalc está carregado?)\n", .{caminho_dispositivo}) catch {};
            return .erro_dispositivo;
        },
        .ACCES, .PERM => {
            err.print("Erro: sem permissão para abrir {s}\n", .{caminho_dispositivo}) catch {};
            return .erro_dispositivo;
        },
        else => |e| {
            err.print("Erro: falha ao abrir {s}: {s}\n", .{ caminho_dispositivo, @tagName(e) }) catch {};
            return .erro_dispositivo;
        },
    }
    const fd: linux.fd_t = @intCast(rc_open);
    defer _ = linux.close(fd); // --- close ---

    // --- ioctl ---
    // O endereço de `req` (na pilha deste processo) vai como terceiro argumento.
    // O kernel copia a struct para dentro, calcula e copia o resultado de volta.
    var req: abi.Req = .{ .a = a, .b = b, .resultado = 0 };
    const rc_ioctl = linux.ioctl(fd, abi.comando(op), @intFromPtr(&req));

    switch (linux.errno(rc_ioctl)) {
        .SUCCESS => {
            out.print("Resultado: {d}\n", .{req.resultado}) catch {};
            return .ok;
        },
        else => |e| {
            err.print("Erro: {s}\n", .{descreverErro(e)}) catch {};
            return .erro_operacao;
        },
    }
}

/// Converte o texto em i32. Isto é só leitura da entrada do usuário (parsing),
/// não uma operação da calculadora.
fn lerOperando(texto: []const u8, err: *Io.Writer) ?i32 {
    return std.fmt.parseInt(i32, texto, 10) catch |e| {
        switch (e) {
            error.Overflow => err.print(
                "Erro: operando '{s}' fora do intervalo de int32 [{d}, {d}]\n",
                .{ texto, std.math.minInt(i32), std.math.maxInt(i32) },
            ) catch {},
            error.InvalidCharacter => err.print("Erro: operando '{s}' não é um número inteiro\n", .{texto}) catch {},
        }
        return null;
    };
}

/// Mensagem para cada errno do contrato do módulo.
fn descreverErro(e: linux.E) []const u8 {
    return switch (e) {
        .DOM => "divisão por zero",
        .RANGE => "transbordamento aritmético (o resultado não cabe em int32)",
        .NOTTY => "comando desconhecido pelo dispositivo",
        .FAULT => "endereço de memória inválido",
        else => @tagName(e),
    };
}

fn uso(err: *Io.Writer) void {
    err.writeAll(
        \\Uso: zigcalc <operação> <a> <b>
        \\
        \\Operações (executadas no kernel, via ioctl em /dev/zigcalc):
        \\  soma   a + b
        \\  sub    a - b
        \\  mult   a * b
        \\  div    a / b   (quociente inteiro)
        \\
        \\a e b são inteiros de 32 bits com sinal.
        \\
    ) catch {};
}
