import Foundation
import ImageIO
@preconcurrency import Vision

enum SmartImageClassifier {
    static let limit = 16

    // Called only in the short-lived, background Vision process.
    static func classify(file: URL?, png: Data?) throws -> [String] {
        let source = try VisionOCRService.indexSource(file: file, png: png)
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 448,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary) else { throw OCRServiceError.unreadableImage }
        let request = VNClassifyImageRequest()
        request.preferBackgroundProcessing = true
        try VNImageRequestHandler(cgImage: thumbnail, options: [:]).perform([request])
        return (request.results ?? []).filter { $0.confidence >= 0.20 }
            .sorted { $0.confidence > $1.confidence }.prefix(limit).map(\.identifier)
    }
}

// One short list of IDs per image. Expand synonyms once per distinct Vision label,
// never per image or per keystroke. The original labels remain language-independent on disk.
struct ImageTagIndex {
    private struct Label {
        let terms: [String]
        let category: String?
    }
    private var labels: [Label] = []
    private var ids: [String: Int] = [:]
    private var images: [String: [Int]] = [:]

    mutating func insert(_ tags: String, name: String) {
        var values: [Int] = []
        for raw in tags.split(separator: " ").prefix(SmartImageClassifier.limit) {
            let id = String(raw)
            if let value = ids[id] {
                values.append(value)
                continue
            }
            let name = id.replacingOccurrences(of: "_", with: " ")
            let parts = name.contains(" ") ? name.components(separatedBy: " ") : []
            let aliases = Self.aliases[id] ?? []
            let terms = [name] + parts + aliases
            ids[id] = labels.count
            values.append(labels.count)
            labels.append(Label(terms: terms, category: aliases.first))
        }
        images[name] = values
    }

    mutating func remove(_ name: String) {
        images[name] = nil
        if images.isEmpty { self = ImageTagIndex() }
    }

    // Each word can match a different tag, e.g. "海边 日落" or "blue sky".
    func matches(_ query: String) throws -> [[Int: String]] {
        guard !images.isEmpty, query.utf8.count <= 160 else { return [] }
        let words = query.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { $0.isWhitespace || $0 == "_" }).map(String.init)
        guard !words.isEmpty, words.count <= 8 else { return [] }
        var result: [[Int: String]] = []
        for word in words {
            var matched = [Int: String]()
            for (i, label) in labels.enumerated() {
                try Task.checkCancellation()
                if let term = label.terms.first(where: { Self.matches(word, $0) }) {
                    matched[i] = term
                }
            }
            if matched.isEmpty { return [] }
            result.append(matched)
        }
        return result
    }

    func excerpt(name: String, matching matches: [[Int: String]]) -> String? {
        guard !matches.isEmpty, let image = images[name] else { return nil }
        var found: [String] = []
        for word in matches {
            guard let term = image.lazy.compactMap({ word[$0] }).first else { return nil }
            if !found.contains(term) { found.append(term) }
        }
        // Give a broad match like “宠物” context without storing translated tags per image.
        if found.contains(where: { $0.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } }) {
            for id in image {
                if found.count >= 3 { break }
                if let category = labels[id].category, !found.contains(category) { found.append(category) }
            }
        }
        return found.joined(separator: " · ")
    }

    private static func matches(_ word: String, _ term: String) -> Bool {
        if term == word { return true }
        if !word.utf8.allSatisfy({ $0 < 128 }) { return term.contains(word) }
        if word.utf8.count >= 4 && term.hasPrefix(word) { return true }
        // Allow one insertion, deletion, substitution or adjacent transposition in longer English words.
        guard word.utf8.count >= 5, term.utf8.allSatisfy({ $0 < 128 }),
              abs(word.utf8.count - term.utf8.count) <= 1 else { return false }
        var a = word.utf8[...], b = term.utf8[...]
        while let c = a.first, b.first == c { a = a.dropFirst(); b = b.dropFirst() }
        if a.count != b.count {
            return a.count > b.count ? a.dropFirst().elementsEqual(b) : b.dropFirst().elementsEqual(a)
        }
        if a.dropFirst().elementsEqual(b.dropFirst()) { return true }
        return a.first == b.dropFirst().first && b.first == a.dropFirst().first
            && a.dropFirst(2).elementsEqual(b.dropFirst(2))
    }

    private static let aliases: [String: [String]] = {
        // Related terms are attached to specific labels, never to OCR or clipboard text.
        let groups = [
            ("cat adult_cat kitten", "猫 猫咪 小猫 喵星人 宠物 貓 貓咪 寵物 动物 動物 kitty cats pet animal ねこ ネコ 고양이"),
            ("dog bulldog beagle husky poodle terrier retriever", "狗 狗狗 小狗 犬 汪星人 宠物 寵物 动物 動物 dogs puppy pet animal いぬ 강아지"),
            ("animal", "动物 動物"),
            ("owl", "猫头鹰 貓頭鷹"),
            ("penguin", "企鹅 企鵝"),
            ("zebra", "斑马 斑馬"),
            ("eagle", "鹰 老鹰"),
            ("parrot", "鹦鹉 鸚鵡"),
            ("rabbit", "兔子 小兔"),
            ("panda", "熊猫 熊貓"),
            ("elephant", "大象"),
            ("horse", "马 馬"),
            ("turtle", "乌龟 海龟"),
            ("bird hummingbird eagle parrot owl", "鸟 鳥 飞鸟 小鸟 动物 birds"),
            ("fish aquarium underwater", "鱼 魚 水下 海底 水族"),
            ("insect butterfly bee", "昆虫 昆蟲"),
            ("people adult child baby", "人 人物 人像 人群 合照 person portrait 인물"),
            ("child baby", "小孩 儿童 兒童 宝宝 kid"),
            ("mountain", "山峰"),
            ("ocean", "海洋"),
            ("beach", "沙滩"),
            ("sky", "天空"),
            ("sunset_sunrise", "日出日落"),
            ("outdoor land sky ocean beach mountain forest lake river hill waterfall sunset_sunrise canyon cliff", "风景 風景 景色 自然 户外 landscape scenery nature"),
            ("beach ocean seashell", "海边 海邊 海洋 大海 海岸 沙滩 沙灘 海滩 海灘 sea coast beach seaside 海 바다"),
            ("water water_body lake river waterfall", "水 水景"),
            ("lake", "湖 湖泊 湖边"),
            ("river", "河 河流"),
            ("waterfall", "瀑布"),
            ("mountain hill cliff canyon", "山 山峰 山地 山景 山脉 群山 mountains"),
            ("rocks cliff", "岩石 石头 悬崖"),
            ("forest tree", "树 樹 树林 森林 林木 woods"),
            ("grass", "草地 草原"),
            ("sunflower", "向日葵 太阳花"),
            ("rose", "玫瑰"),
            ("desert", "沙漠"),
            ("canyon", "峡谷"),
            ("flower flower_arrangement sunflower rose", "花 花朵 鲜花 花卉 flowers"),
            ("plant decorative_plant", "植物 绿植"),
            ("sky blue_sky", "天空 天空景色"),
            ("blue_sky", "蓝天 藍天 晴天"),
            ("cloudy", "云 云朵 雲 多云 阴天 clouds"),
            ("sunset_sunrise", "日落 夕阳 夕陽 晚霞 黄昏 落日 日出 朝霞 sunset sunrise dusk dawn 夕焼け 노을"),
            ("snow winter_sport snowman", "雪 雪景 冬天"),
            ("night_sky aurora", "夜景 夜晚 星空 星星 night"),
            ("cityscape skyscraper", "城市 都市 市区 city skyline"),
            ("building skyscraper bridge", "建筑 建築 房屋 楼房 architecture"),
            ("food restaurant dessert baked_goods bread cake sushi salad seafood meat fruit vegetable pizza", "吃的 美食 食物 饭菜 餐饮 食品 吃饭 吃飯 food meal cuisine 料理 음식"),
            ("restaurant", "餐厅 餐廳 饭店"),
            ("fruit apple banana", "水果"),
            ("drink coffee tea_drink beer wine", "饮料 飲料 饮品 喝的 beverage"),
            ("coffee", "咖啡"),
            ("vehicle car automobile sportscar engine_vehicle", "汽车 汽車 车 交通 cars"),
            ("aircraft airplane airport", "飞机 飛機 航空 机场 plane"),
            ("boat sailboat watercraft", "船 帆船"),
            ("bicycle", "自行车 单车 骑行 bike"),
            ("sport sports_equipment", "运动 運動 体育"),
            ("painting illustrations art", "绘画 插画 插畫 图画 艺术 美术 artwork drawing"),
            ("document printed_page book newspaper", "文档 文檔 文件 文字 资料 纸张 document"),
            ("book", "书 书籍 阅读"),
            ("receipt", "收据 票据 小票 账单 發票 发票 invoice"),
            ("chart diagram flipchart", "图表 圖表 表格 数据 统计 曲线 graph table"),
            ("map", "地图 地圖 导航"),
            ("videogame gamepad games", "游戏 游戏画面 遊戲 gaming"),
            ("ticket", "票 票券 车票 门票"),
            ("laptop", "笔记本 笔记本电脑 筆電"),
            ("computer laptop computer_monitor computer_keyboard", "电脑 電腦 计算机"),
            ("screenshot", "截图 截屏 屏幕 界面 螢幕截圖 screen"),
            ("phone", "手机 電話 电话"),
            ("musical_instrument concert guitar piano", "音乐 音樂 乐器 music")
        ]
        var result: [String: [String]] = [:]
        for (names, terms) in groups {
            let words = terms.split(separator: " ").map(String.init)
            for name in names.split(separator: " ") { result[String(name), default: []] += words }
        }
        return result
    }()
}
