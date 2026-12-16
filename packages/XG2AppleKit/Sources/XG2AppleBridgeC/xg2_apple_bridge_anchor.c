#include "XG2AppleBridgeC.h"

/* Translation-unit anchor so SwiftPM emits the C module cleanly without
 * defining strong/weak xg2_bridge_* symbols that could shadow XG2Core.
 */
int xg2_apple_bridge_c_module_version(void) {
    return 1;
}
