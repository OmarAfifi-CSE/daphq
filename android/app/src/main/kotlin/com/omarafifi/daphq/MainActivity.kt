package com.omarafifi.daphq

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity: FlutterActivity() {
    private var shareHandler: NativeShareHandler? = null
    private var folderHandler: NativeFolderHandler? = null
    private var directFabricHandler: DirectFabricHandler? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        
        folderHandler = NativeFolderHandler(applicationContext, messenger)
        shareHandler = NativeShareHandler(applicationContext, messenger)
        directFabricHandler = DirectFabricHandler(applicationContext, messenger)

        // Process initial intent
        shareHandler?.handleIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        shareHandler?.handleIntent(intent)
    }

    override fun onDestroy() {
        folderHandler?.destroy()
        folderHandler = null
        shareHandler?.destroy()
        shareHandler = null
        directFabricHandler?.destroy()
        directFabricHandler = null
        super.onDestroy()
    }
}

