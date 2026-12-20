/// The version of the shared encoder core. The three apps read this one value, so "the same encoder version"
/// is something a log line or an About screen can show rather than something to take on trust.
/// Raise it when a decision in this package changes what an encode produces or how a copy is written.
public enum EncoderCoreVersion {
    public static let current = "01.02.00"
}
