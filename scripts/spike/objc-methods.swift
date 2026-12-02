// Spike helper (read-only): lists Objective-C methods of a class in a private framework.
// It does NOT invoke any method. Usage: swift objc-methods.swift <framework path> <class> [filter-regex]
import Foundation
import ObjectiveC

let args = CommandLine.arguments
guard args.count >= 3 else { print("usage: objc-methods <framework> <class> [regex]"); exit(2) }
guard dlopen(args[1], RTLD_LAZY) != nil else { print("dlopen failed"); exit(1) }
guard let cls: AnyClass = NSClassFromString(args[2]) else { print("class not found"); exit(1) }
let filter = args.count > 3 ? try! NSRegularExpression(pattern: args[3], options: .caseInsensitive) : nil

func dump(_ c: AnyClass, prefix: String) {
    var n: UInt32 = 0
    guard let list = class_copyMethodList(c, &n) else { return }
    defer { free(list) }
    var names: [String] = []
    for i in 0..<Int(n) {
        let m = list[i]
        let name = NSStringFromSelector(method_getName(m))
        let enc = method_getTypeEncoding(m).map { String(cString: $0) } ?? ""
        names.append("\(prefix)\(name)  \(enc)")
    }
    for s in names.sorted() {
        if let f = filter, f.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) == nil { continue }
        print(s)
    }
}
dump(object_getClass(cls)!, prefix: "+ ")
dump(cls, prefix: "- ")
if let sup = class_getSuperclass(cls) { print("superclass: \(NSStringFromClass(sup))") }
