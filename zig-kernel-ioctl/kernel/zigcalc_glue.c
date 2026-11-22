// SPDX-License-Identifier: GPL-2.0
/*
 * zigcalc_glue.c — camada mínima em C do módulo zigcalc.
 *
 * Responsabilidades (só o que exige as interfaces C do kernel):
 *   1. registrar o dispositivo de caractere /dev/zigcalc (major/minor, cdev, class);
 *   2. ligar a struct file_operations ao dispositivo, com .unlocked_ioctl;
 *   3. copiar a requisição do espaço de usuário (copy_from_user) e o
 *      resultado de volta (copy_to_user);
 *   4. liberar tudo na remoção do módulo.
 *
 * Identificar o comando, validar, calcular e escolher o erro da operação
 * (-EDOM/-ERANGE) é trabalho do código Zig (zigcalc.zig). Aqui só ficam os
 * erros da interface: -ENOTTY quando o Zig não reconhece o comando, e -EFAULT
 * quando a cópia de/para o processo falha.
 */

#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

#include <linux/module.h>
#include <linux/init.h>
#include <linux/fs.h>
#include <linux/cdev.h>
#include <linux/device.h>
#include <linux/uaccess.h>
#include <linux/version.h>
#include <linux/atomic.h>
#include <linux/sched.h>    /* current, task_pid_nr */

#include "zigcalc_ioctl.h"

#define ZIGCALC_NOME "zigcalc"

/* Funções implementadas em Zig (zigcalc.zig), exportadas com a ABI C. */
extern int zig_comando_valido(unsigned int cmd);
extern int zig_executar(unsigned int cmd, struct zigcalc_req *req);

static dev_t zigcalc_devt;          /* major + minor alocados dinamicamente */
static struct cdev zigcalc_cdev;
static struct class *zigcalc_class;
static struct device *zigcalc_device;

/* Só estatística para o log; a calculadora em si não tem estado compartilhado. */
static atomic64_t zigcalc_total = ATOMIC64_INIT(0);

static long zigcalc_ioctl(struct file *filp, unsigned int cmd, unsigned long arg)
{
	/*
	 * `arg` é um endereço do processo. Nunca é desreferenciado aqui:
	 * só copy_from_user/copy_to_user tocam essa memória. Elas impedem que um
	 * endereço do kernel seja usado (no 6.18/x86_64, copy_from_user usa
	 * mask_user_address e copy_to_user usa access_ok) e tratam falhas de
	 * página pela tabela de exceções, sem derrubar o kernel.
	 */
	void __user *uarg = (void __user *)arg;
	struct zigcalc_req req;  /* cópia local, na pilha do kernel desta chamada */
	int ret;

	/* 1. Comando reconhecido? (decidido em Zig) */
	if (!zig_comando_valido(cmd)) {
		pr_info_ratelimited("pid %d: comando desconhecido 0x%08x -> -ENOTTY\n",
				    task_pid_nr(current), cmd);
		return -ENOTTY;
	}

	/* 2. Traz a struct do espaço de usuário. */
	if (copy_from_user(&req, uarg, sizeof(req))) {
		pr_info_ratelimited("pid %d: ponteiro de usuário inválido %px -> -EFAULT\n",
				    task_pid_nr(current), uarg);
		return -EFAULT;
	}

	/* 3. Calcula (em Zig). Retorna 0 ou -errno. */
	ret = zig_executar(cmd, &req);
	if (ret) {
		pr_info_ratelimited("pid %d: cmd 0x%08x a=%d b=%d -> erro %d\n",
				    task_pid_nr(current), cmd, req.a, req.b, ret);
		return ret;
	}

	/* 4. Devolve a struct com o resultado. */
	if (copy_to_user(uarg, &req, sizeof(req)))
		return -EFAULT;

	atomic64_inc(&zigcalc_total);
	pr_info_ratelimited("pid %d: cmd 0x%08x a=%d b=%d -> resultado=%d\n",
			    task_pid_nr(current), cmd, req.a, req.b, req.resultado);
	return 0;
}

static int zigcalc_open(struct inode *inode, struct file *filp)
{
	pr_debug("open pelo pid %d\n", task_pid_nr(current));
	return 0;
}

static int zigcalc_release(struct inode *inode, struct file *filp)
{
	pr_debug("release pelo pid %d\n", task_pid_nr(current));
	return 0;
}

static const struct file_operations zigcalc_fops = {
	.owner          = THIS_MODULE,      /* impede rmmod enquanto houver fd aberto */
	.open           = zigcalc_open,
	.release        = zigcalc_release,
	.unlocked_ioctl = zigcalc_ioctl,
	.compat_ioctl   = compat_ptr_ioctl, /* clientes 32 bits em kernel 64 bits */
	.llseek         = noop_llseek,
};

/*
 * Permissão do nó /dev/zigcalc: leitura e escrita para todos (0666), para o
 * cliente rodar sem root. A assinatura do callback ganhou `const` no 6.2.
 */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 2, 0)
static char *zigcalc_devnode(const struct device *dev, umode_t *mode)
#else
static char *zigcalc_devnode(struct device *dev, umode_t *mode)
#endif
{
	if (mode)
		*mode = 0666;
	return NULL;
}

/*
 * Confere na carga se os comandos do header C batem com os reconhecidos pelo
 * código Zig. Se alguém mudar um lado e esquecer o outro, o insmod falha em
 * vez de o módulo responder -ENOTTY para tudo.
 */
static int zigcalc_verificar_abi(void)
{
	static const unsigned int cmds[] = {
		ZIGCALC_SOMA, ZIGCALC_SUB, ZIGCALC_MULT, ZIGCALC_DIV,
	};
	unsigned int i;

	for (i = 0; i < ARRAY_SIZE(cmds); i++) {
		if (!zig_comando_valido(cmds[i])) {
			pr_err("comando 0x%08x do header C não é reconhecido pelo Zig\n", cmds[i]);
			return -EINVAL;
		}
	}
	return 0;
}

static int __init zigcalc_init(void)
{
	int ret;

	ret = zigcalc_verificar_abi();
	if (ret)
		return ret;

	/* Pede ao kernel um major livre e 1 minor (fs/char_dev.c). */
	ret = alloc_chrdev_region(&zigcalc_devt, 0, 1, ZIGCALC_NOME);
	if (ret) {
		pr_err("alloc_chrdev_region falhou: %d\n", ret);
		return ret;
	}

	/* Associa (major, minor) -> zigcalc_fops. */
	cdev_init(&zigcalc_cdev, &zigcalc_fops);
	zigcalc_cdev.owner = THIS_MODULE;
	ret = cdev_add(&zigcalc_cdev, zigcalc_devt, 1);
	if (ret) {
		pr_err("cdev_add falhou: %d\n", ret);
		goto err_regiao;
	}

	/*
	 * Classe + device: publicam o dispositivo em /sys/class/zigcalc/zigcalc.
	 * O devtmpfs cria /dev/zigcalc, e o uevent aciona o mdev, que aplica as
	 * regras do /etc/mdev.conf.
	 * class_create() perdeu o parâmetro `owner` no 6.4.
	 */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 4, 0)
	zigcalc_class = class_create(ZIGCALC_NOME);
#else
	zigcalc_class = class_create(THIS_MODULE, ZIGCALC_NOME);
#endif
	if (IS_ERR(zigcalc_class)) {
		ret = PTR_ERR(zigcalc_class);
		pr_err("class_create falhou: %d\n", ret);
		goto err_cdev;
	}
	zigcalc_class->devnode = zigcalc_devnode;

	zigcalc_device = device_create(zigcalc_class, NULL, zigcalc_devt, NULL, ZIGCALC_NOME);
	if (IS_ERR(zigcalc_device)) {
		ret = PTR_ERR(zigcalc_device);
		pr_err("device_create falhou: %d\n", ret);
		goto err_class;
	}

	pr_info("carregado: /dev/%s major=%d minor=%d (operações em Zig)\n",
		ZIGCALC_NOME, MAJOR(zigcalc_devt), MINOR(zigcalc_devt));
	return 0;

err_class:
	class_destroy(zigcalc_class);
err_cdev:
	cdev_del(&zigcalc_cdev);
err_regiao:
	unregister_chrdev_region(zigcalc_devt, 1);
	return ret;
}

static void __exit zigcalc_exit(void)
{
	/* Ordem inversa do init. */
	device_destroy(zigcalc_class, zigcalc_devt);
	class_destroy(zigcalc_class);
	cdev_del(&zigcalc_cdev);
	unregister_chrdev_region(zigcalc_devt, 1);
	pr_info("descarregado: %lld operações concluídas com sucesso\n",
		(long long)atomic64_read(&zigcalc_total));
}

module_init(zigcalc_init);
module_exit(zigcalc_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("Aline Douaki, Guilherme Biribilli e Mateus Borba");
MODULE_DESCRIPTION("Calculadora em Zig 0.16.0 exposta por /dev/zigcalc via ioctl");
MODULE_VERSION("1.0");
