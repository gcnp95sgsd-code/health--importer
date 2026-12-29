import SwiftUI
import HealthKit
import UniformTypeIdentifiers

// 健康数据导入器：只在本地读 export.xml，写回 HealthKit。不联网。
struct ContentView: View {
    @State private var showPicker = false
    @State private var status = "先在「文件」里解压 export.zip，得到 export.xml，再点下面按钮选它。"
    @State private var importing = false
    @State private var count = 0
    let store = HKHealthStore()

    var body: some View {
        VStack(spacing: 20) {
            Text("健康数据导入").font(.title).bold()
            Text(status).multilineTextAlignment(.center).padding()
            if importing { ProgressView() }
            Text("已导入 \(count) 条")
            Button("选择 export.xml 开始导入") { showPicker = true }
                .buttonStyle(.borderedProminent)
                .disabled(importing)
        }
        .padding()
        .fileImporter(isPresented: $showPicker, allowedContentTypes: [.xml, .data]) { result in
            if case .success(let url) = result { start(url: url) }
        }
    }

    func start(url: URL) {
        importing = true; count = 0
        status = "正在请求健康权限…"
        let types = Importer.allTypes()
        store.requestAuthorization(toShare: types, read: []) { ok, _ in
            guard ok else {
                DispatchQueue.main.async { status = "没拿到健康权限，去设置里打开。"; importing = false }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let imp = Importer(store: store) { n in
                    DispatchQueue.main.async { count = n; status = "导入中，别切后台…" }
                }
                let total = imp.run(url: url)
                DispatchQueue.main.async {
                    importing = false; count = total
                    status = total > 0 ? "导入完成，共 \(total) 条。去健康 App 看看。" : "没导入成功，确认选的是 export.xml。"
                }
            }
        }
    }
}

final class Importer: NSObject, XMLParserDelegate {
    let store: HKHealthStore
    let progress: (Int) -> Void
    var batch: [HKSample] = []
    var total = 0
    let sem = DispatchSemaphore(value: 0)
    let fmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    init(store: HKHealthStore, progress: @escaping (Int) -> Void) {
        self.store = store; self.progress = progress
    }

    static func quantityMap() -> [String: (HKQuantityTypeIdentifier, HKUnit)] {
        [
            "HKQuantityTypeIdentifierStepCount": (.stepCount, .count()),
            "HKQuantityTypeIdentifierDistanceWalkingRunning": (.distanceWalkingRunning, .meter()),
            "HKQuantityTypeIdentifierActiveEnergyBurned": (.activeEnergyBurned, .kilocalorie()),
            "HKQuantityTypeIdentifierBasalEnergyBurned": (.basalEnergyBurned, .kilocalorie()),
            "HKQuantityTypeIdentifierHeartRate": (.heartRate, HKUnit.count().unitDivided(by: .minute())),
            "HKQuantityTypeIdentifierRestingHeartRate": (.restingHeartRate, HKUnit.count().unitDivided(by: .minute())),
            "HKQuantityTypeIdentifierWalkingHeartRateAverage": (.walkingHeartRateAverage, HKUnit.count().unitDivided(by: .minute())),
            "HKQuantityTypeIdentifierHeartRateVariabilitySDNN": (.heartRateVariabilitySDNN, .secondUnit(with: .milli)),
            "HKQuantityTypeIdentifierOxygenSaturation": (.oxygenSaturation, .percent()),
            "HKQuantityTypeIdentifierRespiratoryRate": (.respiratoryRate, HKUnit.count().unitDivided(by: .minute())),
            "HKQuantityTypeIdentifierBodyMass": (.bodyMass, .gramUnit(with: .kilo)),
            "HKQuantityTypeIdentifierHeight": (.height, .meter()),
            "HKQuantityTypeIdentifierBodyFatPercentage": (.bodyFatPercentage, .percent()),
            "HKQuantityTypeIdentifierAppleExerciseTime": (.appleExerciseTime, .minute()),
            "HKQuantityTypeIdentifierAppleStandTime": (.appleStandTime, .minute()),
            "HKQuantityTypeIdentifierFlightsClimbed": (.flightsClimbed, .count()),
            "HKQuantityTypeIdentifierVO2Max": (.vo2Max, HKUnit(from: "ml/kg*min")),
            "HKQuantityTypeIdentifierAppleSleepingWristTemperature": (.appleSleepingWristTemperature, .degreeCelsius()),
            "HKQuantityTypeIdentifierDietaryWater": (.dietaryWater, .liter()),
            "HKQuantityTypeIdentifierDietaryEnergyConsumed": (.dietaryEnergyConsumed, .kilocalorie()),
            "HKQuantityTypeIdentifierDietaryProtein": (.dietaryProtein, .gram()),
            "HKQuantityTypeIdentifierDietaryCarbohydrates": (.dietaryCarbohydrates, .gram()),
            "HKQuantityTypeIdentifierDietaryFatTotal": (.dietaryFatTotal, .gram()),
        ]
    }

    static func allTypes() -> Set<HKSampleType> {
        var s = Set<HKSampleType>()
        for (id, _) in quantityMap().values {
            if let t = HKObjectType.quantityType(forIdentifier: id) { s.insert(t) }
        }
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { s.insert(sleep) }
        s.insert(HKObjectType.workoutType())
        return s
    }

    func run(url: URL) -> Int {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let parser = XMLParser(contentsOf: url) else { return 0 }
        parser.delegate = self
        parser.parse()
        flush()
        return total
    }

    func flush() {
        guard !batch.isEmpty else { return }
        let items = batch; batch = []
        store.save(items) { _, _ in self.sem.signal() }
        sem.wait()
        total += items.count
        progress(total)
    }

    func add(_ sample: HKSample) {
        batch.append(sample)
        if batch.count >= 500 { flush() }
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        guard let startS = a["startDate"], let endS = a["endDate"],
              let start = fmt.date(from: startS), let end = fmt.date(from: endS) else { return }
        if element == "Record", let type = a["type"] {
            if type == "HKCategoryTypeIdentifierSleepAnalysis",
               let v = a["value"], let cat = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) {
                let map: [String: Int] = [
                    "HKCategoryValueSleepAnalysisInBed": HKCategoryValueSleepAnalysis.inBed.rawValue,
                    "HKCategoryValueSleepAnalysisAsleepUnspecified": HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue,
                    "HKCategoryValueSleepAnalysisAwake": HKCategoryValueSleepAnalysis.awake.rawValue,
                    "HKCategoryValueSleepAnalysisAsleepCore": HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                    "HKCategoryValueSleepAnalysisAsleepDeep": HKCategoryValueSleepAnalysis.asleepDeep.rawValue,
                    "HKCategoryValueSleepAnalysisAsleepREM": HKCategoryValueSleepAnalysis.asleepREM.rawValue,
                ]
                if let raw = map[v] {
                    add(HKCategorySample(type: cat, value: raw, start: start, end: end))
                }
            } else if let (id, unit) = Importer.quantityMap()[type],
                      let v = a["value"], let value = Double(v),
                      let qt = HKObjectType.quantityType(forIdentifier: id) {
                // 导出文件里血氧/体脂是 0-1 小数，和 percent 单位一致，直接用
                add(HKQuantitySample(type: qt, quantity: HKQuantity(unit: unit, doubleValue: value), start: start, end: end))
            }
        } else if element == "Workout", let act = a["workoutActivityType"] {
            let raw = act.replacingOccurrences(of: "HKWorkoutActivityType", with: "")
            let map: [String: HKWorkoutActivityType] = [
                "TraditionalStrengthTraining": .traditionalStrengthTraining,
                "FunctionalStrengthTraining": .functionalStrengthTraining,
                "Walking": .walking, "Running": .running, "Cycling": .cycling,
                "Swimming": .swimming, "Hiking": .hiking, "Yoga": .yoga,
                "HighIntensityIntervalTraining": .highIntensityIntervalTraining,
                "Elliptical": .elliptical, "Rowing": .rowing, "Other": .other,
            ]
            let type = map[raw] ?? .other
            let kcal = Double(a["totalEnergyBurned"] ?? "") ?? 0
            let energy = kcal > 0 ? HKQuantity(unit: .kilocalorie(), doubleValue: kcal) : nil
            let w = HKWorkout(activityType: type, start: start, end: end,
                              duration: end.timeIntervalSince(start),
                              totalEnergyBurned: energy, totalDistance: nil, metadata: nil)
            add(w)
        }
    }
}
