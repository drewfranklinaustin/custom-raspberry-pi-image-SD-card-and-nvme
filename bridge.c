#include <jni.h>
#include <stddef.h>

extern size_t strlen(const char* s);

JNIEXPORT jint JNICALL
Java_NativeBridge_addNumbers(JNIEnv* env, jclass clazz, jint a, jint b) {
    (void)env;
    (void)clazz;
    return a + b;
}

JNIEXPORT jstring JNICALL
Java_NativeBridge_getSystemMessage(JNIEnv* env, jclass clazz, jstring input) {
    (void)clazz;
    const char* str = (*env)->GetStringUTFChars(env, input, 0);
    size_t len = strlen(str);
    (*env)->ReleaseStringUTFChars(env, input, str);

    if (len > 0) {
        return (*env)->NewStringUTF(env, "Bionic libc.so strlen() succeeded!");
    }
    return (*env)->NewStringUTF(env, "Empty input");
}

