package cn.andysheng.phoneuse.mobile

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import cn.andysheng.phoneuse.mobile.ui.AppRoot
import cn.andysheng.phoneuse.mobile.ui.theme.PhoneUseTheme

class MainActivity : ComponentActivity() {
    private val model: AppViewModel by viewModels()
    private var stopped = false

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        setContent {
            PhoneUseTheme {
                AppRoot(model)
            }
        }
    }

    override fun onStart() {
        super.onStart()
        // Macs may have restarted or come and gone while the app was in the background.
        if (stopped) model.store.restartBrowsing() else model.store.startBrowsing()
        if (stopped) model.connection?.resume()
        stopped = false
    }

    override fun onStop() {
        super.onStop()
        stopped = true
        model.store.stopBrowsing()
    }
}
