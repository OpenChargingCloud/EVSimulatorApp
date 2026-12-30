/// ISO 15118-20's SECC time as it stands on the wire: microseconds, in the `TimeStamp` of every message
/// header (`[V2G20-1534]`) and in `MeterInfo.MeterTimestamp`. A port of the C# `SeccTime`.
///
/// Until 2026-12-30 this car sent and read whole seconds. Against EVerest 2026.10.x, which sends
/// microseconds, the `TimeAnchor` of its `EVPowerProfile` then no longer fitted in 64 bits, and in Swift
/// that is a trap rather than a wrong number. -2 is different: its `EVSETimeStamp` and `TMeter` are seconds.
public enum SeccTime {

    public static let microsecondsPerSecond: UInt64 = 1_000_000

    /// How far a station's clock may be off for its stamp still to be taken as seconds: a day.
    private static let secondsWindow: UInt64 = 86_400

    /// April 2022, when -20 was published. A clock before that is not set.
    private static let firstPossible: UInt64 = 1_648_771_200_000_000

    /// Year 9999. Beyond it a stamp is no time, and sums with it could leave 64 bits.
    private static let lastPossible: UInt64 = 253_402_300_799_000_000

    /// Whether a car whose own clock says this knows the time at all (`[V2G20-1535]`).
    public static func isKnown(_ ownMicroseconds: UInt64) -> Bool { ownMicroseconds >= firstPossible }

    /// Whether a station's stamp can be a time.
    public static func isTime(_ microseconds: UInt64) -> Bool { microseconds <= lastPossible }

    /// A station's `stamp` in microseconds; `ownMicroseconds` is this car's clock at that moment.
    ///
    /// Stamps are microseconds. But Josev, eVDriveFlow and EVerest up to 2026.02 send seconds, and read as
    /// microseconds that is half an hour after the epoch. So a value that is within a day of our own clock
    /// when read as seconds is taken as seconds. A station that counts from its own start (`[V2G20-1532]`)
    /// could be mistaken for one only during a fraction of a second.
    public static func microseconds(_ stamp: UInt64, ownMicroseconds: UInt64) -> UInt64 {
        let own  = ownMicroseconds / microsecondsPerSecond
        let away = stamp > own ? stamp - own : own - stamp
        // The first day after the epoch is no clock that could vouch for anything. Wrapping, because the
        // stamp is the station's and must not be able to stop the app.
        return own > secondsWindow && away <= secondsWindow ? stamp &* microsecondsPerSecond : stamp
    }
}
