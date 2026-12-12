// Registers the bundle warm-up observer when the test bundle is loaded (see BundleWarmUp.swift).
extern void hashmarkRegisterBundleWarmUp(void);
__attribute__((constructor)) static void hashmarkBundleWarmUpConstructor(void) {
    hashmarkRegisterBundleWarmUp();
}
