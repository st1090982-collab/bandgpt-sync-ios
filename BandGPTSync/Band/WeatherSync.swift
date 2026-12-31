import Foundation

/// 簡明天氣 (com.application.zaona.weather, by zaona, Apache-2.0) sync.
///
/// Protocol facts read from the author's public sources
/// (zaona/simple-weather band app + zaona/simple-weather-astrobox-v2-plugin
/// synchronizer; no code copied, only the wire format):
/// - Phone launches the quick app (QAIC 20/4), sends plain text "start",
///   band replies JSON {"action":"ready",...} (advanced sync handshake,
///   up to 5 tries in the official synchronizer).
/// - Weather itself is ONE interconnect message containing a whole JSON
///   string in QWeather shape:
///   {code:"200", locationId, updateTime, location,
///    daily:[{fxDate,tempMax,tempMin,textDay,textNight,iconDay,iconNight,
///            windDirDay,windScaleDay,humidity,precip,uvIndex,
///            sunrise,sunset,moonPhase,...}],
///    hourly:[{fxTime,temp,icon,text,windDir,windScale,humidity,pop,precip}],
///    alerts:[]}
///   The band validates, writes weather.txt, then displays it.
/// - The official synchronizer gets that JSON from the author's server
///   (host/key compiled in, not public), so this app builds the same
///   shape itself from Open-Meteo (free, no key) instead. locationId is
///   "lat,lon": the band only uses it for its own backend auto-refresh,
///   which will not resolve for our payload — re-sync from here instead.
/// - Band 10 is on the band app's advanced-feature blacklist (hourly /
///   alerts auto-refresh off there); we still send 72h hourly, the index
///   pages render whatever hourly list is stored.
enum WeatherSync {
    static let packageName = "com.application.zaona.weather"

    /// A place the user can pick without typing. Presets cover Taiwan;
    /// "current" is filled in from CoreLocation by the UI layer.
    struct Place: Identifiable, Equatable {
        var id: String
        var name: String
        var latitude: Double
        var longitude: Double
        var timezone: String

        static let presets: [Place] = [
            Place(id: "taipei", name: "台北", latitude: 25.033, longitude: 121.565, timezone: "Asia/Taipei"),
            Place(id: "newtaipei", name: "新北", latitude: 25.017, longitude: 121.462, timezone: "Asia/Taipei"),
            Place(id: "taoyuan", name: "桃園", latitude: 24.993, longitude: 121.301, timezone: "Asia/Taipei"),
            Place(id: "hsinchu", name: "新竹", latitude: 24.803, longitude: 120.968, timezone: "Asia/Taipei"),
            Place(id: "taichung", name: "台中", latitude: 24.137, longitude: 120.687, timezone: "Asia/Taipei"),
            Place(id: "chiayi", name: "嘉義", latitude: 23.480, longitude: 120.449, timezone: "Asia/Taipei"),
            Place(id: "tainan", name: "台南", latitude: 22.999, longitude: 120.227, timezone: "Asia/Taipei"),
            Place(id: "kaohsiung", name: "高雄", latitude: 22.620, longitude: 120.312, timezone: "Asia/Taipei"),
            Place(id: "keelung", name: "基隆", latitude: 25.128, longitude: 121.742, timezone: "Asia/Taipei"),
            Place(id: "yilan", name: "宜蘭", latitude: 24.702, longitude: 121.738, timezone: "Asia/Taipei"),
            Place(id: "hualien", name: "花蓮", latitude: 23.987, longitude: 121.601, timezone: "Asia/Taipei"),
            Place(id: "taitung", name: "台東", latitude: 22.755, longitude: 121.144, timezone: "Asia/Taipei"),
        ]
    }

    /// Forecast lengths offered in the UI.
    static let dayOptions = [3, 5, 7]

    struct Result {
        var json: String
        var summary: String
    }

    enum WeatherError: LocalizedError {
        case cityNotFound(String)
        case http(String)
        case badData(String)
        var errorDescription: String? {
            switch self {
            case .cityNotFound(let city): return "找不到城市「\(city)」，換個寫法試試（例如 台北 / Taipei）"
            case .http(let what): return "天氣 API 失敗：\(what)"
            case .badData(let what): return "天氣資料異常：\(what)"
            }
        }
    }

    /// Fetch `days` of daily (3/5/7) + hourly for a picked / located
    /// place — no typing, no geocoding round-trip.
    static func fetchPayload(place: Place, days: Int) async throws -> Result {
        let days = dayOptions.contains(days) ? days : 7
        let lat = place.latitude
        let lon = place.longitude
        let placeName = place.name
        let timezone = place.timezone

        var fc = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        fc.queryItems = [
            URLQueryItem(name: "latitude", value: String(lat)),
            URLQueryItem(name: "longitude", value: String(lon)),
            URLQueryItem(name: "daily", value: "weather_code,temperature_2m_max,temperature_2m_min,sunrise,sunset,uv_index_max,precipitation_sum,wind_speed_10m_max,wind_direction_10m_dominant"),
            URLQueryItem(name: "hourly", value: "temperature_2m,relative_humidity_2m,precipitation_probability,precipitation,weather_code,wind_speed_10m,wind_direction_10m,is_day"),
            URLQueryItem(name: "timezone", value: timezone),
            URLQueryItem(name: "forecast_days", value: String(days)),
        ]
        let forecast = try await getJson(fc.url!)
        guard let dailyRaw = forecast["daily"] as? [String: Any],
              let hourlyRaw = forecast["hourly"] as? [String: Any],
              let dates = dailyRaw["time"] as? [String], !dates.isEmpty else {
            throw WeatherError.badData("沒有 daily 資料")
        }
        let utcOffset = Int(number(forecast["utc_offset_seconds"]) ?? 0)

        // Hourly humidity averaged per local date, for the daily card.
        let hourlyTimes = hourlyRaw["time"] as? [String] ?? []
        let hourlyHumidity = doubles(hourlyRaw["relative_humidity_2m"])
        var humidityByDate: [String: [Double]] = [:]
        for (index, time) in hourlyTimes.enumerated() where index < hourlyHumidity.count {
            humidityByDate[String(time.prefix(10)), default: []].append(hourlyHumidity[index])
        }

        let codes = ints(dailyRaw["weather_code"])
        let tempMax = doubles(dailyRaw["temperature_2m_max"])
        let tempMin = doubles(dailyRaw["temperature_2m_min"])
        let sunrise = dailyRaw["sunrise"] as? [String] ?? []
        let sunset = dailyRaw["sunset"] as? [String] ?? []
        let uv = doubles(dailyRaw["uv_index_max"])
        let precipSum = doubles(dailyRaw["precipitation_sum"])
        let windMax = doubles(dailyRaw["wind_speed_10m_max"])
        let windDir = doubles(dailyRaw["wind_direction_10m_dominant"])

        var daily: [[String: Any]] = []
        for index in dates.indices {
            let code = index < codes.count ? codes[index] : 0
            let mapped = mapCode(code)
            let humidityValues = humidityByDate[dates[index]] ?? []
            let humidity = humidityValues.isEmpty ? 0
                : Int((humidityValues.reduce(0, +) / Double(humidityValues.count)).rounded())
            daily.append([
                "fxDate": dates[index],
                "tempMax": intString(at: index, in: tempMax),
                "tempMin": intString(at: index, in: tempMin),
                "textDay": mapped.text,
                "textNight": mapped.text,
                "iconDay": mapped.day,
                "iconNight": mapped.night,
                "windDirDay": windDirText(at: index, in: windDir),
                "windDirNight": windDirText(at: index, in: windDir),
                "windScaleDay": windScale(at: index, in: windMax),
                "windScaleNight": windScale(at: index, in: windMax),
                "humidity": String(humidity),
                "precip": index < precipSum.count ? String(format: "%.1f", precipSum[index]) : "0.0",
                "uvIndex": index < uv.count ? String(Int(uv[index].rounded())) : "0",
                "sunrise": index < sunrise.count ? String(sunrise[index].suffix(5)) : "",
                "sunset": index < sunset.count ? String(sunset[index].suffix(5)) : "",
                "moonPhase": moonPhase(dateString: dates[index]),
            ])
        }

        // Hourly: from the current local hour, up to 72 entries
        // (3 days = 72h; longer daily ranges keep the same 72h cap).
        let nowLocal = Date().addingTimeInterval(TimeInterval(utcOffset))
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let nowKey = formatter.string(from: nowLocal)
        var start = hourlyTimes.firstIndex { $0 >= nowKey } ?? 0
        if start > 0 { start -= 0 }
        let hTemp = doubles(hourlyRaw["temperature_2m"])
        let hCode = ints(hourlyRaw["weather_code"])
        let hPop = doubles(hourlyRaw["precipitation_probability"])
        let hPrecip = doubles(hourlyRaw["precipitation"])
        let hWind = doubles(hourlyRaw["wind_speed_10m"])
        let hWindDir = doubles(hourlyRaw["wind_direction_10m"])
        let hIsDay = ints(hourlyRaw["is_day"])
        var hourly: [[String: Any]] = []
        for index in start..<min(start + min(days * 24, 72), hourlyTimes.count) {
            let mapped = mapCode(index < hCode.count ? hCode[index] : 0)
            let isDay = index < hIsDay.count ? hIsDay[index] != 0 : true
            hourly.append([
                "fxTime": fxTime(hourlyTimes[index], utcOffset: utcOffset),
                "temp": intString(at: index, in: hTemp),
                "icon": isDay ? mapped.day : mapped.night,
                "text": mapped.text,
                "windDir": windDirText(at: index, in: hWindDir),
                "windScale": windScale(at: index, in: hWind),
                "humidity": index < hourlyHumidity.count ? String(Int(hourlyHumidity[index].rounded())) : "0",
                "pop": index < hPop.count ? String(Int(hPop[index].rounded())) : "0",
                "precip": index < hPrecip.count ? String(format: "%.1f", hPrecip[index]) : "0.0",
            ])
        }

        let iso = ISO8601DateFormatter()
        let payload: [String: Any] = [
            "code": "200",
            "locationId": "\(lat),\(lon)",
            "updateTime": iso.string(from: Date()),
            "location": placeName,
            "daily": daily,
            "hourly": hourly,
            "alerts": [[String: Any]](),
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard let json = String(data: data, encoding: .utf8) else {
            throw WeatherError.badData("JSON 組裝失敗")
        }
        let today = daily.first
        let summary = "\(placeName) \(today?["textDay"] as? String ?? "") "
            + "\(today?["tempMin"] as? String ?? "?")°/\(today?["tempMax"] as? String ?? "?")°"
            + "，daily \(daily.count) 天、hourly \(hourly.count) 小時，\(json.utf8.count) bytes"
        return Result(json: json, summary: summary)
    }

    // MARK: - Helpers

    private static func getJson(_ url: URL) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw WeatherError.http("\(url.host ?? "") HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WeatherError.badData("\(url.host ?? "") 回的不是 JSON 物件")
        }
        return object
    }

    private static func number(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }

    private static func doubles(_ value: Any?) -> [Double] {
        (value as? [Any])?.map { number($0) ?? 0 } ?? []
    }

    private static func ints(_ value: Any?) -> [Int] {
        (value as? [Any])?.map { Int(number($0) ?? 0) } ?? []
    }

    private static func intString(at index: Int, in values: [Double]) -> String {
        index < values.count ? String(Int(values[index].rounded())) : "0"
    }

    /// Open-Meteo local "yyyy-MM-dd'T'HH:mm" → QWeather fxTime with offset.
    private static func fxTime(_ local: String, utcOffset: Int) -> String {
        let sign = utcOffset >= 0 ? "+" : "-"
        let absOffset = abs(utcOffset)
        return String(format: "%@:00%@%02d:%02d", local, sign, absOffset / 3600, (absOffset % 3600) / 60)
    }

    private static func windDirText(at index: Int, in values: [Double]) -> String {
        guard index < values.count else { return "北風" }
        let dirs = ["北風", "東北風", "東風", "東南風", "南風", "西南風", "西風", "西北風"]
        let normalized = values[index].truncatingRemainder(dividingBy: 360)
        let slot = Int(((normalized + 22.5) / 45).rounded(.down)) % 8
        return dirs[(slot + 8) % 8]
    }

    /// km/h → Beaufort-ish scale string like QWeather's "3-4".
    private static func windScale(at index: Int, in values: [Double]) -> String {
        guard index < values.count else { return "1" }
        let kmh = values[index]
        let bounds: [Double] = [1, 6, 12, 20, 29, 39, 50, 62, 75, 89, 103, 118]
        var scale = 0
        for (i, bound) in bounds.enumerated() where kmh >= bound { scale = i + 1 }
        return scale <= 1 ? "1" : "\(scale - 1)-\(scale)"
    }

    /// Rough moon phase name from synodic age (display only).
    private static func moonPhase(dateString: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        guard let date = formatter.date(from: dateString) else { return "" }
        // Known new moon 2000-01-06 18:14 UTC.
        let age = date.timeIntervalSince1970 / 86400 - 10962.76
        let phase = age.truncatingRemainder(dividingBy: 29.53058867)
        switch phase {
        case ..<1.8, 27.7...: return "新月"
        case ..<5.5: return "眉月"
        case ..<9.2: return "上弦月"
        case ..<12.9: return "盈凸月"
        case ..<16.6: return "滿月"
        case ..<20.3: return "虧凸月"
        case ..<24.0: return "下弦月"
        default: return "殘月"
        }
    }

    /// WMO weather code → QWeather icon day/night + Traditional text.
    private static func mapCode(_ code: Int) -> (text: String, day: Int, night: Int) {
        switch code {
        case 0: return ("晴", 100, 150)
        case 1: return ("晴間多雲", 103, 153)
        case 2: return ("多雲", 101, 151)
        case 3: return ("陰", 104, 104)
        case 45, 48: return ("霧", 501, 501)
        case 51, 53, 55: return ("毛毛雨", 309, 309)
        case 56, 57: return ("凍雨", 313, 313)
        case 61: return ("小雨", 305, 305)
        case 63: return ("中雨", 306, 306)
        case 65: return ("大雨", 307, 307)
        case 66, 67: return ("凍雨", 313, 313)
        case 71: return ("小雪", 400, 400)
        case 73: return ("中雪", 401, 401)
        case 75: return ("大雪", 402, 402)
        case 77: return ("雪粒", 402, 402)
        case 80: return ("陣雨", 300, 350)
        case 81: return ("陣雨", 301, 351)
        case 82: return ("暴雨", 310, 310)
        case 85, 86: return ("陣雪", 407, 407)
        case 95: return ("雷陣雨", 302, 302)
        case 96, 99: return ("雷陣雨伴冰雹", 304, 304)
        default: return ("多雲", 101, 151)
        }
    }
}
