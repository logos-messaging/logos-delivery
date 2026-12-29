## Logos Delivery API layer: logos_delivery/{api,messaging}
##
## Kept out of all_tests_waku because refc caps a binary at 3500 GC-traced
## globals (nimRegisterGlobalMarker), and the combined suite had reached it.

import ./testlib/junit

# Waku API tests
import ./api/test_all

# Messaging API tests
import ./messaging/test_all

# Library API tests
import ./ffi/[test_malformed_json, test_mix_api, test_messaging_api, test_node_api]
