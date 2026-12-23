## Builds a node from the configuration of the command line.

{.push raises: [].}

import results, chronos
import
  logos_delivery/api/conf/logos_delivery_conf,
  logos_delivery/logos_delivery,
  logos_delivery/waku/factory/app_callbacks,
  ./cli_args

export logos_delivery

proc applyMessagingFlags(self: NodeAppConf, messaging: var MessagingConf) =
  ## Sets each Messaging API flag the command line gives.
  if self.reliabilityEnabled.isSome():
    messaging.reliability = self.reliabilityEnabled.get()
  if self.anonymityLevel.isSome():
    messaging.anonymityLevel = self.anonymityLevel.get()

proc resolveCliConf*(conf: NodeAppConf): Result[LogosDeliveryConf, string] =
  ## CLI translation: `conf.messagingApi` mounts the messaging client above the
  ## kernel.
  let kernel = conf.kernel
  if not conf.messagingApi:
    if conf.hasMessagingFlags():
      return err("the Messaging API flags require --messaging-api")
    return LogosDeliveryConf.init(kernel)
  var messaging = MessagingConf()
  conf.applyMessagingFlags(messaging)
  return LogosDeliveryConf.init(kernel, messaging)

proc new*(
    T: type LogosDelivery, conf: NodeAppConf, appCallbacks: AppCallbacks = nil
): Future[Result[LogosDelivery, string]] {.async.} =
  ## CLI adapter: translates the logosdeliverynode config and builds the stack.
  let resolved = resolveCliConf(conf).valueOr:
    return err("failed to translate the configuration: " & error)
  return await LogosDelivery.new(resolved, appCallbacks)

{.pop.}
