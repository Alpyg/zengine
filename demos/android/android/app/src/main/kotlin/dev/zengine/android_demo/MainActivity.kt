package dev.zengine.android_demo

import android.os.Bundle
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import org.libsdl.app.SDLActivity

/**
 * SDL3 owns the window, the native thread and the Vulkan swapchain. This
 * activity only loads the native libraries.
 */
class MainActivity : SDLActivity() {
    companion object {
        init {
            System.loadLibrary("SDL3")
            System.loadLibrary("android")
        }
    }

    /**
     * SDL3 loads the last entry and calls its `SDL_main`. The default list uses
     * `libmain.so`; this app's Zig library is `libandroid.so`.
     */
    override fun getLibraries(): Array<String> = arrayOf("SDL3", "android")

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.enableEdgeToEdge(window)
        hideSystemUi()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) hideSystemUi()
    }

    private fun hideSystemUi() {
        window.decorView.post {
            val controller = WindowCompat.getInsetsController(window, window.decorView)
            controller.systemBarsBehavior =
                WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            controller.hide(WindowInsetsCompat.Type.systemBars())
        }
    }
}
