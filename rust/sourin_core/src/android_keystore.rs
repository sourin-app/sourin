use android_native_keyring_store::{AndroidContext, Store};
use jni::{objects::JObject, sys::jboolean, JNIEnv};

#[no_mangle]
pub extern "system" fn Java_app_sourin_sourin_1spike_MainActivity_initializeKeystore(
    mut env: JNIEnv,
    _activity: JObject,
    app: JObject,
) -> jboolean {
    if keyring::get_default_store().is_some() {
        return 1;
    }
    let Ok(context) = AndroidContext::new(&mut env, &app) else {
        return 0;
    };
    let Ok(store) = Store::new_with_context(context, Default::default()) else {
        return 0;
    };
    keyring::set_default_store(store);
    1
}
