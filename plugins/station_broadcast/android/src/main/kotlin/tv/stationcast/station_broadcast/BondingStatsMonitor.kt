package tv.stationcast.station_broadcast

class BondingStatsMonitor {
    companion object {
        fun emptyStats(): Map<String, Any?> = mapOf(
            "bondingActive" to false,
            "bondingWifi" to false,
            "bondingCell" to false,
            "wifiBps" to 0.0,
            "cellBps" to 0.0,
        )
    }

    fun sample(bondingProxy: SrtlaBondingProxy?): Map<String, Any?> {
        val telemetry = bondingProxy?.linkTelemetry()
        return mapOf(
            "bondingActive" to (bondingProxy != null),
            "bondingWifi" to (telemetry?.get("wifi") == true),
            "bondingCell" to (telemetry?.get("cellular") == true),
            "wifiBps" to ((telemetry?.get("wifiBps") as? Number)?.toDouble() ?: 0.0),
            "cellBps" to ((telemetry?.get("cellBps") as? Number)?.toDouble() ?: 0.0),
        )
    }
}
