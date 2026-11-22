//! Build dos programas em espaço de usuário e dos testes unitários.
//! O módulo do kernel NÃO é construído aqui: ele usa o Kbuild (ver Makefile).
//!
//!   zig build            -> zig-out/bin/zigcalc e zig-out/bin/zigcalc-sonda
//!   zig build test       -> testes das operações Zig, fora do kernel (Etapa 2)

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // O Makefile passa -Doptimize=ReleaseSafe: mantém as verificações de
    // segurança do Zig no cliente (em espaço de usuário elas não custam nada).
    const optimize = b.standardOptimizeOption(.{});

    // Contrato binário (struct + números de comando), compartilhado com o kernel.
    // O cliente importa só isto, e não o arquivo com as operações.
    const abi = b.createModule(.{
        .root_source_file = b.path("kernel/zigcalc_abi.zig"),
        .target = target,
        .optimize = optimize,
    });

    const cliente = b.addExecutable(.{
        .name = "zigcalc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("client/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigcalc_abi", .module = abi }},
        }),
    });
    b.installArtifact(cliente);

    const sonda = b.addExecutable(.{
        .name = "zigcalc-sonda",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sonda.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zigcalc_abi", .module = abi }},
        }),
    });
    b.installArtifact(sonda);

    // Testes das operações (kernel/zigcalc.zig) rodando como programa comum.
    const testes = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("kernel/zigcalc.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const rodar_testes = b.addRunArtifact(testes);
    const passo_teste = b.step("test", "Testa as operações Zig fora do kernel");
    passo_teste.dependOn(&rodar_testes.step);
}
