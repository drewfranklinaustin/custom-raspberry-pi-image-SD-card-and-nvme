public class NativeBridge {
    static {
        System.loadLibrary("bridge");
    }
    public static native int addNumbers(int a, int b);
    public static native String getSystemMessage(String input);

    public static void main(String[] args) {
        System.out.println("JNI Result 19 + 23 = " + addNumbers(19, 23));
        System.out.println(getSystemMessage("Hello from PiDroid"));
    }
}
