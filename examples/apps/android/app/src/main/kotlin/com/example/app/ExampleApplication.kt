package com.example.app

import android.app.Application
import com.apitrace.APITraceHarFile

/**
 * Writes the recorder's history to a HAR file when the first activity is launched with
 * `APITRACE_HAR_FILE=1`, so a mock bundle can be imported from a real run. Capture itself is
 * turned on by [ApiClient] for that launch only.
 */
class ExampleApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        APITraceHarFile.enableFromLaunchIntent(this)
    }
}
