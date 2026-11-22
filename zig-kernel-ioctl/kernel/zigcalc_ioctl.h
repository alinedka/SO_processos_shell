/* SPDX-License-Identifier: GPL-2.0 */
/*
 * zigcalc_ioctl.h — contrato binário entre o módulo zigcalc e o espaço de usuário.
 *
 * Este header é a referência do lado C. O mesmo contrato está descrito em Zig
 * em kernel/zigcalc_abi.zig (usado pelo código Zig do módulo e pelo cliente).
 * Na carga do módulo, zigcalc_glue.c confere se os números de comando gerados
 * aqui com _IOWR são reconhecidos pelo código Zig; se não forem, o insmod falha.
 */
#ifndef ZIGCALC_IOCTL_H
#define ZIGCALC_IOCTL_H

#ifdef __KERNEL__
#include <linux/types.h>   /* int32_t no kernel */
#include <linux/ioctl.h>   /* _IOWR */
#else
#include <stdint.h>
#include <sys/ioctl.h>
#endif

/*
 * Estrutura trocada a cada ioctl. Três int32_t sem padding: 12 bytes, alinhamento 4.
 * O espaço de usuário preenche a e b; o módulo devolve o resultado.
 */
struct zigcalc_req {
	int32_t a;
	int32_t b;
	int32_t resultado;
};

/* Número "mágico" (tipo) dos comandos, ver Documentation/userspace-api/ioctl/ioctl-number.rst */
#define ZIGCALC_MAGIC 'z'

/*
 * _IOWR: o processo escreve a struct (a, b) e lê a struct (resultado).
 * O tamanho da struct faz parte do número do comando, então um cliente
 * compilado com uma struct diferente recebe -ENOTTY em vez de dados corrompidos.
 */
#define ZIGCALC_SOMA _IOWR(ZIGCALC_MAGIC, 1, struct zigcalc_req)
#define ZIGCALC_SUB  _IOWR(ZIGCALC_MAGIC, 2, struct zigcalc_req)
#define ZIGCALC_MULT _IOWR(ZIGCALC_MAGIC, 3, struct zigcalc_req)
#define ZIGCALC_DIV  _IOWR(ZIGCALC_MAGIC, 4, struct zigcalc_req)

#endif /* ZIGCALC_IOCTL_H */
