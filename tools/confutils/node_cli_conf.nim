## The kernel options of the logosdeliverynode command line, and their
## translation to the per-layer configs. `NodeLibConf` has the ones of the
## library.

import results, chronos, confutils, confutils/defs, confutils/std/net
import
  logos_delivery/waku/common/logging,
  logos_delivery/waku/waku_mix,
  logos_delivery/api/conf/
    [kernel_options, kernel_conf_from_options, logos_delivery_conf, modes]

export kernel_options, kernel_conf_from_options, logos_delivery_conf

type NodeCliConf* = object of KernelOptions
  configFile* {.
    desc: "Loads configuration from a TOML file (cmd-line parameters take precedence)",
    name: "config-file"
  .}: Opt[InputFile]

proc defaultKernelConf*(
    modeFlags = DefaultKernelModeFlags
): Result[NodeCliConf, string] =
  ## The kernel config with its defaults. With `modeFlags = ModeProtocolFlags()`,
  ## the protocol flags stay unset, so that a mode can set them first.
  try:
    var conf = NodeCliConf.load(version = "", cmdLine = @[])
    applyModeFlags(conf, modeFlags)
    return ok(conf)
  except CatchableError:
    return err("exception in defaultKernelConf: " & getCurrentExceptionMsg())

proc init*(
    T: type LogosDeliveryConf, cli: NodeCliConf
): Result[LogosDeliveryConf, string] =
  ## A kernel-only node, from `cli` as-is.
  let kernel = KernelConf.init(cli).valueOr:
    return err("invalid kernel-only config: " & error)
  return ok(LogosDeliveryConf(kernelConf: kernel))

proc init*(
    T: type LogosDeliveryConf, cli: NodeCliConf, messagingConf: MessagingConf
): Result[LogosDeliveryConf, string] =
  ## A node with the Messaging API, from `cli` as-is.
  let kernel = KernelConf.init(cli).valueOr:
    return err("invalid kernel config of a messaging node: " & error)
  return
    ok(LogosDeliveryConf(kernelConf: kernel, messagingConf: Opt.some(messagingConf)))
