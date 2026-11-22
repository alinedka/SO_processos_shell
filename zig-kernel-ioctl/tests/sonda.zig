//! zigcalc-sonda — ferramenta de TESTE (não é o cliente).
//!
//! Gera de propósito requisições que o cliente `zigcalc` nunca enviaria, para
//! verificar que o módulo as rejeita sem comprometer o kernel:
//!
//!   zigcalc-sonda cmd-invalido      ioctl com nr inexistente        -> ENOTTY
//!   zigcalc-sonda tamanho-errado    _IOWR com struct de 8 bytes     -> ENOTTY
//!   zigcalc-sonda tipo-errado       _IOWR com outro número mágico   -> ENOTTY
//!   zigcalc-sonda ponteiro-nulo     arg = NULL                      -> EFAULT
//!   zigcalc-sonda ponteiro-kernel   arg = endereço do kernel        -> EFAULT
//!   zigcalc-sonda concorrente T N   T threads, N ioctls cada, no MESMO fd;
//!                                   confere todos os resultados
//!
//! Saída: 0 se o comportamento observado for o esperado, 1 caso contrário.

const std = @import("std");
const abi = @import("zigcalc_abi");

const linux = std.os.linux;
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var out_buf: [512]u8 = undefined;
    var out_w = Io.File.stdout().writerStreaming(io, &out_buf);
    const out = &out_w.interface;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const ok = executar(args, out);
    out.flush() catch {};
    std.process.exit(if (ok) 0 else 1);
}

fn abrir(out: *Io.Writer) ?linux.fd_t {
    const rc = linux.openat(linux.AT.FDCWD, "/dev/zigcalc", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    const e = linux.errno(rc);
    if (e != .SUCCESS) {
        out.print("FALHA: não abriu /dev/zigcalc: {s}\n", .{@tagName(e)}) catch {};
        return null;
    }
    return @intCast(rc);
}

fn esperarErro(out: *Io.Writer, nome: []const u8, cmd: u32, arg: usize, esperado: linux.E) bool {
    const fd = abrir(out) orelse return false;
    defer _ = linux.close(fd);

    const obtido = linux.errno(linux.ioctl(fd, cmd, arg));
    const ok = obtido == esperado;
    out.print("{s}: {s} cmd=0x{x:0>8} arg=0x{x} -> {s} (esperado {s})\n", .{
        if (ok) "OK" else "FALHA", nome, cmd, arg, @tagName(obtido), @tagName(esperado),
    }) catch {};
    return ok;
}

fn executar(args: []const [:0]const u8, out: *Io.Writer) bool {
    if (args.len < 2) {
        out.writeAll("uso: zigcalc-sonda <cmd-invalido|tamanho-errado|tipo-errado|ponteiro-nulo|ponteiro-kernel|concorrente T N>\n") catch {};
        return false;
    }
    const modo = args[1];
    var req: abi.Req = .{ .a = 1, .b = 2, .resultado = 0 };
    const ptr = @intFromPtr(&req);

    if (std.mem.eql(u8, modo, "cmd-invalido")) {
        return esperarErro(out, modo, linux.IOCTL.IOWR(abi.magic, 99, abi.Req), ptr, .NOTTY);
    } else if (std.mem.eql(u8, modo, "tamanho-errado")) {
        const Pequena = extern struct { a: i32, b: i32 };
        return esperarErro(out, modo, linux.IOCTL.IOWR(abi.magic, @intFromEnum(abi.Op.soma), Pequena), ptr, .NOTTY);
    } else if (std.mem.eql(u8, modo, "tipo-errado")) {
        return esperarErro(out, modo, linux.IOCTL.IOWR('Q', @intFromEnum(abi.Op.soma), abi.Req), ptr, .NOTTY);
    } else if (std.mem.eql(u8, modo, "ponteiro-nulo")) {
        return esperarErro(out, modo, abi.comando(.soma), 0, .FAULT);
    } else if (std.mem.eql(u8, modo, "ponteiro-kernel")) {
        // Endereço na metade superior do espaço virtual (área do kernel em x86_64).
        // No Linux 6.18/x86_64, copy_from_user() não chama access_ok(): ele usa
        // mask_user_address(), que troca qualquer endereço acima de USER_PTR_MAX
        // por USER_PTR_MAX (nunca mapeado). A cópia gera page fault, e a tabela de
        // exceções (_ASM_EXTABLE_UA -> fixup_exception) faz a cópia devolver os
        // bytes não copiados; o glue C então retorna -EFAULT. A memória do kernel
        // nunca é lida.
        return esperarErro(out, modo, abi.comando(.soma), 0xffff_8880_0000_0000, .FAULT);
    } else if (std.mem.eql(u8, modo, "concorrente")) {
        if (args.len != 4) {
            out.writeAll("uso: zigcalc-sonda concorrente <threads> <iterações>\n") catch {};
            return false;
        }
        const t = std.fmt.parseInt(u32, args[2], 10) catch return false;
        const n = std.fmt.parseInt(u32, args[3], 10) catch return false;
        return concorrente(out, t, n);
    }
    out.print("modo desconhecido: {s}\n", .{modo}) catch {};
    return false;
}

const Compartilhado = struct {
    fd: linux.fd_t,
    iteracoes: u32,
    erros: std.atomic.Value(u32) = .init(0),
    feitas: std.atomic.Value(u32) = .init(0),
};

fn trabalhador(c: *Compartilhado, id: u32) void {
    var i: u32 = 0;
    while (i < c.iteracoes) : (i += 1) {
        // Cada thread usa operandos diferentes, para detectar resultados trocados
        // entre threads. O valor esperado é calculado aqui só para CONFERIR.
        const a: i32 = @intCast(id * 1_000_000 + i);
        const b: i32 = @intCast(i);
        var req: abi.Req = .{ .a = a, .b = b, .resultado = 0 };
        const rc = linux.ioctl(c.fd, abi.comando(.soma), @intFromPtr(&req));
        if (linux.errno(rc) != .SUCCESS or req.resultado != a + b) {
            _ = c.erros.fetchAdd(1, .monotonic);
        }
        _ = c.feitas.fetchAdd(1, .monotonic);
    }
}

fn concorrente(out: *Io.Writer, threads: u32, iteracoes: u32) bool {
    if (threads == 0 or threads > 256 or iteracoes > 1_000_000) {
        out.writeAll("FALHA: use 1..256 threads e no máximo 1000000 iterações\n") catch {};
        return false;
    }
    const fd = abrir(out) orelse return false;
    defer _ = linux.close(fd);

    var c: Compartilhado = .{ .fd = fd, .iteracoes = iteracoes };
    var handles: [256]std.Thread = undefined;
    var criadas: u32 = 0;
    while (criadas < threads) : (criadas += 1) {
        handles[criadas] = std.Thread.spawn(.{}, trabalhador, .{ &c, criadas }) catch {
            out.writeAll("FALHA: não foi possível criar thread\n") catch {};
            break;
        };
    }
    for (handles[0..criadas]) |h| h.join();

    const erros = c.erros.load(.monotonic);
    const feitas = c.feitas.load(.monotonic);
    const ok = erros == 0 and criadas == threads and feitas == threads * iteracoes;
    out.print("{s}: concorrente {d} threads x {d} ioctls no mesmo fd = {d} requisições, {d} erros\n", .{
        if (ok) "OK" else "FALHA", threads, iteracoes, feitas, erros,
    }) catch {};
    return ok;
}
