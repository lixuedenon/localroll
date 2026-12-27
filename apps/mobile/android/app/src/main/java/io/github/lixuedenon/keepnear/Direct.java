// apps/mobile/android/app/src/main/java/io/github/lixuedenon/keepnear/Direct.java
package io.github.lixuedenon.keepnear;

import android.content.Context;

/**
 * The direct connection's library (keepnear-net, p2p/src/ffi.rs) is handed
 * the app's context: Android tells the network's DNS only to Java. The name
 * of this class is part of the library.
 */
public final class Direct {
    private Direct() {}

    public static native boolean init(Context app);
}
