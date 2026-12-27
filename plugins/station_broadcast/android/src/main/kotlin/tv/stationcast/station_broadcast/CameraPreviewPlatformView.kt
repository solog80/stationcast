package tv.stationcast.station_broadcast

import android.content.Context
import android.os.Build
import android.view.Gravity
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.widget.FrameLayout
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

class CameraPreviewPlatformView(
    context: Context,
    private val engine: BroadcastEngine
) : PlatformView {
    private val root = FrameLayout(context)
    private val streampackSurfaceView = SurfaceView(context)
    private val audioMeterView = AudioMeterView(context)

    init {
        root.addView(
            streampackSurfaceView,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        )
        val meterLp = FrameLayout.LayoutParams(
            FrameLayout.LayoutParams.WRAP_CONTENT,
            FrameLayout.LayoutParams.WRAP_CONTENT,
            Gravity.START or Gravity.CENTER_VERTICAL
        ).apply {
            leftMargin = (12f * context.resources.displayMetrics.density).toInt()
        }
        root.addView(audioMeterView, meterLp)
        engine.audioMeterView = audioMeterView
        // Prevent API 34+ SurfaceView destruction when UI overlays appear
        if (Build.VERSION.SDK_INT >= 34) {
            streampackSurfaceView.setSurfaceLifecycle(SurfaceView.SURFACE_LIFECYCLE_FOLLOWS_ATTACHMENT)
        }


        streampackSurfaceView.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) {
                streampackSurfaceView.unsplitMotionEvents()
                engine.setPreviewSurface(holder.surface)
                engine.updateSurfaceFixedSize()
            }

            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                streampackSurfaceView.unsplitMotionEvents()
                engine.setPreviewSurface(holder.surface)
                engine.updateSurfaceFixedSize()
            }

            override fun surfaceDestroyed(holder: SurfaceHolder) {
                engine.setPreviewSurface(null)
            }
        })
        engine.previewSurfaceView = streampackSurfaceView
        engine.updateSurfaceFixedSize()

        val currentSurface = streampackSurfaceView.holder.surface
        if (currentSurface != null && currentSurface.isValid) {
            engine.setPreviewSurface(currentSurface)
        }
    }

    private fun View.unsplitMotionEvents() {
        var walk: View? = this
        while (walk != null) {
            (walk as? android.view.ViewGroup)?.isMotionEventSplittingEnabled = false
            walk = walk.parent as? View
        }
    }

    override fun getView(): View = root

    override fun dispose() {
        engine.setPreviewSurface(null)
        engine.previewSurfaceView = null
        if (engine.audioMeterView === audioMeterView) {
            engine.audioMeterView = null
        }
        root.removeAllViews()
    }
}

class CameraPreviewFactory(
    private val engine: BroadcastEngine
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView =
        CameraPreviewPlatformView(context, engine)
}
