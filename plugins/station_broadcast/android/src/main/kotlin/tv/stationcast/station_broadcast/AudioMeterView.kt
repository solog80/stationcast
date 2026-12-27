package tv.stationcast.station_broadcast

import android.content.Context
import android.graphics.Canvas
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.view.MotionEvent
import android.view.View
import kotlin.math.roundToInt

/**
 * Thin native audio meter drawn above the camera preview SurfaceView.
 *
 * Ballistics (attack/decay/peak-hold) are computed once in Dart and shared with
 * the iOS Flutter meter; this view only paints the values it is given. Drawing
 * natively keeps the Flutter widget tree idle while live, avoiding HCPP's
 * per-frame GPU memory growth from continuous Flutter repaints.
 */
class AudioMeterView(context: Context) : View(context) {
    private val density = resources.displayMetrics.density

    private val pad = 6f * density
    private val barW = 9f * density
    private val barH = 72f * density
    private val barGap = 4f * density
    private val labelGap = 3f * density
    private val labelHeight = 11f * density
    private val containerW = pad * 2 + barW * 2 + barGap
    private val containerH = pad * 2 + barH + labelGap + labelHeight
    private val corner = 6f * density
    private val barCorner = 2f * density

    private val bgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = 0xD916181D.toInt() // surface @ 85%
    }
    private val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1f * density
        color = 0x1AFFFFFF
    }
    private val trackPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = 0xFF1E2128.toInt()
    }
    private val markPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1f * density
        color = 0x1FFFFFFF
    }
    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        shader = LinearGradient(
            0f,
            pad + barH,
            0f,
            pad,
            intArrayOf(
                0xFF56EB84.toInt(),
                0xFF56EB84.toInt(),
                0xFFF5D052.toInt(),
                0xFFFF5C52.toInt(),
            ),
            floatArrayOf(0f, 0.70f, 0.90f, 1f),
            Shader.TileMode.CLAMP,
        )
    }
    private val peakPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.5f * density
    }
    private val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = 0x8AFFFFFF.toInt()
        textSize = 9f * density
        typeface = Typeface.DEFAULT_BOLD
        textAlign = Paint.Align.CENTER
    }
    private val barRect = RectF()

    private var levelL = 0f
    private var peakL = 0f
    private var peakDbL = -60f
    private var levelR = 0f
    private var peakR = 0f
    private var peakDbR = -60f
    private var lastPeakColor = 0

    init {
        setWillNotDraw(false)
        isClickable = false
        isFocusable = false
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        visibility = GONE
    }

    fun update(
        visible: Boolean,
        leftLevel: Float,
        leftPeak: Float,
        leftPeakDb: Float,
        rightLevel: Float,
        rightPeak: Float,
        rightPeakDb: Float,
    ) {
        val targetVis = if (visible) VISIBLE else GONE
        if (visibility != targetVis) visibility = targetVis
        if (!visible) return
        if (leftLevel == levelL && leftPeak == peakL && leftPeakDb == peakDbL &&
            rightLevel == levelR && rightPeak == peakR && rightPeakDb == peakDbR
        ) {
            return
        }
        levelL = leftLevel
        peakL = leftPeak
        peakDbL = leftPeakDb
        levelR = rightLevel
        peakR = rightPeak
        peakDbR = rightPeakDb
        invalidate()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        setMeasuredDimension(containerW.roundToInt(), containerH.roundToInt())
    }

    override fun onTouchEvent(event: MotionEvent?): Boolean = false

    override fun onDraw(canvas: Canvas) {
        val w = width.toFloat()
        val h = height.toFloat()
        canvas.drawRoundRect(0f, 0f, w, h, corner, corner, bgPaint)
        val bw = borderPaint.strokeWidth / 2f
        canvas.drawRoundRect(bw, bw, w - bw, h - bw, corner, corner, borderPaint)

        drawBar(canvas, pad, levelL, peakL, peakDbL)
        drawBar(canvas, pad + barW + barGap, levelR, peakR, peakDbR)

        val baseline = pad + barH + labelGap - labelPaint.fontMetrics.ascent
        val leftCx = pad + barW / 2f
        val rightCx = pad + barW + barGap + barW / 2f
        canvas.drawText("L", leftCx, baseline, labelPaint)
        canvas.drawText("R", rightCx, baseline, labelPaint)
    }

    private fun drawBar(
        canvas: Canvas,
        x: Float,
        level: Float,
        peak: Float,
        peakDb: Float,
    ) {
        val top = pad
        val bottom = pad + barH
        barRect.set(x, top, x + barW, bottom)
        canvas.drawRoundRect(barRect, barCorner, barCorner, trackPaint)

        for (markFrac in MARK_FRACTIONS) {
            val y = top + barH * (1f - markFrac)
            canvas.drawLine(x, y, x + barW, y, markPaint)
        }

        val fillH = barH * level.coerceIn(0f, 1f)
        if (fillH > 0f) {
            barRect.set(x, bottom - fillH, x + barW, bottom)
            canvas.drawRoundRect(barRect, barCorner, barCorner, fillPaint)
        }

        val peakFrac = peak.coerceIn(0f, 1f)
        if (peakFrac > 0.01f) {
            val color = when {
                peakDb >= -6f -> 0xFFFF5C52.toInt()
                peakDb >= -18f -> 0xFFF5D052.toInt()
                else -> 0xFF56EB84.toInt()
            }
            if (color != lastPeakColor) {
                lastPeakColor = color
                peakPaint.color = color
            }
            val y = (top + barH * (1f - peakFrac))
                .coerceIn(top, bottom - density)
            canvas.drawLine(x, y, x + barW, y, peakPaint)
        }
    }

    companion object {
        // -6 dB, -18 dB, -36 dB on a -60..0 dB scale.
        private val MARK_FRACTIONS = floatArrayOf(0.9f, 0.7f, 0.4f)
    }
}
