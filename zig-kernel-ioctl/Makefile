# Makefile principal do zig-kernel-ioctl.
#
#   make              compila o módulo (zigcalc.ko) e o cliente (zigcalc)
#   make modulo       só o módulo, via Kbuild
#   make cliente      só o cliente e a sonda de testes, via zig build
#   make unit         testes das operações Zig fora do kernel
#   make test         bateria completa no kernel (precisa de root)
#   make load/unload  insmod/rmmod
#   make clean        apaga os artefatos

ZIG     ?= zig
KVER    ?= $(shell uname -r)
KDIR    ?= /lib/modules/$(KVER)/build
OPTIMIZE ?= ReleaseSafe

PROJ := $(CURDIR)

.PHONY: all modulo cliente unit test load unload info clean

all: modulo cliente

# O Kbuild do kernel instalado (pacote linux-lts-dev ou equivalente) lê kernel/Kbuild.
# M= aponta a pasta do módulo; ZIG= repassa o compilador para a regra do objeto Zig.
modulo:
	$(MAKE) -C $(KDIR) M=$(PROJ)/kernel ZIG=$(ZIG) modules
	cp $(PROJ)/kernel/zigcalc.ko $(PROJ)/zigcalc.ko

cliente:
	$(ZIG) build -Doptimize=$(OPTIMIZE) --prefix $(PROJ)/zig-out
	cp $(PROJ)/zig-out/bin/zigcalc $(PROJ)/zigcalc
	cp $(PROJ)/zig-out/bin/zigcalc-sonda $(PROJ)/zigcalc-sonda

unit:
	$(ZIG) build test --summary all

test: all
	sh $(PROJ)/tests/test.sh

load: modulo
	insmod $(PROJ)/zigcalc.ko
	ls -l /dev/zigcalc

unload:
	rmmod zigcalc

info: modulo
	modinfo $(PROJ)/zigcalc.ko

clean:
	-$(MAKE) -C $(KDIR) M=$(PROJ)/kernel clean
	rm -rf $(PROJ)/zig-out $(PROJ)/.zig-cache $(PROJ)/kernel/.zig-cache
	rm -f $(PROJ)/zigcalc.ko $(PROJ)/zigcalc $(PROJ)/zigcalc-sonda
