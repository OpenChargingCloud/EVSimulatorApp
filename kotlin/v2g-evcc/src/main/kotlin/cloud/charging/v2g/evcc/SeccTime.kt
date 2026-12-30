package cloud.charging.v2g.evcc

/**
 * ISO 15118-20's SECC time as it stands on the wire: microseconds, in the `TimeStamp` of every message
 * header (`[V2G20-1534]`) and in `MeterInfo.MeterTimestamp`. A port of the C# `SeccTime`.
 *
 * Until 2026-12-30 this car sent and read whole seconds. Against EVerest 2026.10.x, which sends
 * microseconds, the `TimeAnchor` of its `EVPowerProfile` then overflowed 64 bits. -2 is different: its
 * `EVSETimeStamp` and `TMeter` are seconds.
 */
object SeccTime {

    const val MICROSECONDS_PER_SECOND: ULong = 1_000_000u

    /** How far a station's clock may be off for its stamp still to be taken as seconds: a day. */
    private const val SECONDS_WINDOW: ULong = 86_400u

    /** April 2022, when -20 was published. A clock before that is not set. */
    private const val FIRST_POSSIBLE: ULong = 1_648_771_200_000_000u

    /** Year 9999. Beyond it a stamp is no time, and sums with it could leave 64 bits. */
    private const val LAST_POSSIBLE: ULong = 253_402_300_799_000_000u

    /** Whether a car whose own clock says this knows the time at all (`[V2G20-1535]`). */
    fun isKnown(ownMicroseconds: ULong): Boolean = ownMicroseconds >= FIRST_POSSIBLE

    /** Whether a station's stamp can be a time. */
    fun isTime(microseconds: ULong): Boolean = microseconds <= LAST_POSSIBLE

    /**
     * A station's [stamp] in microseconds; [ownMicroseconds] is this car's clock at that moment.
     *
     * Stamps are microseconds. But Josev, eVDriveFlow and EVerest up to 2026.02 send seconds, and read
     * as microseconds that is half an hour after the epoch. So a value that is within a day of our own
     * clock when read as seconds is taken as seconds. A station that counts from its own start
     * (`[V2G20-1532]`) could be mistaken for one only during a fraction of a second.
     */
    fun microseconds(stamp: ULong, ownMicroseconds: ULong): ULong {
        val own  = ownMicroseconds / MICROSECONDS_PER_SECOND
        val away = if (stamp > own) stamp - own else own - stamp
        // The first day after the epoch is no clock that could vouch for anything.
        return if (own > SECONDS_WINDOW && away <= SECONDS_WINDOW) stamp * MICROSECONDS_PER_SECOND else stamp
    }
}
