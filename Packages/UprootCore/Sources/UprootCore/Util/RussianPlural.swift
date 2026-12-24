/// Selects the Russian noun form for an integer count. The app supplies the words.
public enum RussianPlural {
    /// These forms correspond to the endings used after 1, 2 and 5.
    public enum Form: Sendable {
        case one, few, many
    }

    /// The last digit determines the form except when the count ends in 11 through 14.
    public static func form(for count: Int) -> Form {
        // The magnitude of Int.min fits in UInt but would overflow Int.
        let lastTwo = count.magnitude % 100
        if (11...14).contains(lastTwo) { return .many }
        return switch lastTwo % 10 {
        case 1: .one
        case 2...4: .few
        default: .many
        }
    }
}
