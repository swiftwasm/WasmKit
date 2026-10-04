// The overlay generated from `wit/world.wit` declares `GreeterExports` and
// calls into the type named `GreeterExportsImpl` from each exported function.
struct GreeterExportsImpl: GreeterExports {
    static func greet(who: Person, mood: Mood) -> String {
        switch mood {
        case .cheerful: return "Hello, \(who.name)! You are \(who.age) years young."
        case .grumpy: return "Oh. It's you, \(who.name)."
        }
    }

    static func countVowels(text: String) -> UInt32 {
        UInt32(text.lowercased().filter { "aeiou".contains($0) }.count)
    }

    static func oldest(people: [Person]) -> Person? {
        people.max { $0.age < $1.age }
    }
}
