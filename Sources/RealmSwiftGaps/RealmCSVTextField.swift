import SwiftUI
import Combine
import RealmSwift

@available(macOS 13.0, iOS 16.0, *)
public struct RealmCSVTextField<ObjectType>: View where ObjectType: RealmSwift.Object & Identifiable {
    @ObservedRealmObject var object: ObjectType
    @Binding var objectValue: RealmSwift.List<String>
    
    @State private var realtimeValue = ""
    @State private var publisher = PassthroughSubject<String, Never>()
    var label: String
    
    var valueChanged: ((_ value: String) -> Void)?
    
    @State private var debounceSeconds = 1.110
    
    public var body: some View {
        TextField(label, text: $realtimeValue,  axis: .vertical)
            .disableAutocorrection(true)
            .task {
                Task { @MainActor in
                    guard !object.isInvalidated, !objectValue.isInvalidated else { return }
                    realtimeValue = objectValue.joined(separator: ",")
                }
            }
            .onChange(of: realtimeValue) { value in
                publisher.send(value)
            }
            .onReceive(
                publisher.debounce(
                    for: .seconds(debounceSeconds),
                    scheduler: DispatchQueue.main
                )
            ) { value in
                guard !object.isInvalidated else { return }
                if Self.applyCSVValues(value, to: objectValue) {
                    valueChanged?(value)
                }
            }
    }

    static func applyCSVValues(_ value: String, to list: RealmSwift.List<String>) -> Bool {
        guard !list.isInvalidated,
              list.joined(separator: ",") != value else {
            return false
        }
        let values = value.split(separator: ",").map { String($0) }
        if list.realm != nil {
            let target = list.isFrozen ? list.thaw() : list
            guard let target,
                  !target.isInvalidated,
                  let realm = target.realm else {
                return false
            }
            if realm.isInWriteTransaction {
                guard !target.isInvalidated else { return false }
                target.removeAll()
                target.append(objectsIn: values)
            } else {
                do {
                    let didApply = try realm.writeIfAvailable {
                        guard !target.isInvalidated else { return false }
                        target.removeAll()
                        target.append(objectsIn: values)
                        return true
                    }
                    return didApply
                } catch {
                    return false
                }
            }
        } else {
            list.removeAll()
            list.append(objectsIn: values)
        }
        return true
    }
    
    public init(_ title: String, object: ObjectType, objectValue: Binding<RealmSwift.List<String>>) {
        self.object = object
        _objectValue = objectValue
        self.label = title
    }
}
