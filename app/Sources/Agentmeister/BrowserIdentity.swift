import AppKit
import WebKit

/// Часовой пояс и язык страны выхода для окна браузера через proxy, как у сессий агентов (proxy timezone и
/// proxy locale). Профиль Chrome получает оба целиком (TZ процесса, --lang, --accept-lang). Встроенное окно WebKit
/// только пояс: сайт видит его через JS, а WebKit берет его из системы, поэтому скрипт в начале каждой страницы и
/// каждого фрейма подменяет Date и Intl. В Web Workers скрипт не попадает, там остается пояс Mac.
struct BrowserIdentity: Equatable {
    /// Имя пояса IANA, например Asia/Tbilisi. Nil: как у Mac.
    var zone: String?
    /// Язык BCP 47, например en-US. Nil: как у Mac.
    var language: String?

    var isEmpty: Bool { zone == nil && language == nil }

    /// Пояс и язык маршрута окна: у каскада по стране его выхода, у подписки по ее выходу.
    static func of(_ route: BrowserRoute, _ proxy: AppState.Proxy?) -> BrowserIdentity {
        switch route {
        case .direct: return BrowserIdentity()
        case .cascade: return BrowserIdentity(zone: valid(proxy?.timezoneZone), language: tag(proxy?.localeName))
        case .subscription(let name):
            let sub = proxy?.subscriptions?.first { $0.name == name }
            return BrowserIdentity(zone: valid(sub?.zone), language: tag(sub?.locale))
        }
    }

    /// en_US.UTF-8 -> en-US. Только язык и страна из букв.
    static func tag(_ locale: String?) -> String? {
        guard let locale, locale.range(of: #"^[a-z]{2,3}_[A-Z]{2}(\.[A-Za-z0-9-]+)?\z"#, options: .regularExpression) != nil
        else { return nil }
        let pair = locale.split(separator: ".")[0].split(separator: "_")
        return "\(pair[0])-\(pair[1])"
    }

    /// Имя пояса без кавычек и путей: оно попадает в текст скрипта.
    static func valid(_ zone: String?) -> String? {
        guard let zone, zone.range(of: #"^[A-Za-z][A-Za-z0-9_+-]*(/[A-Za-z0-9_+-]+){0,2}\z"#, options: .regularExpression) != nil,
              TimeZone(identifier: zone) != nil else { return nil }
        return zone
    }

    /// Языки для --accept-lang Chrome: en-US,en. Только список, веса q Chrome расставляет сам, а с весом в списке
    /// navigator.languages получал "en;q=0.9".
    var languageList: String? {
        guard let language else { return nil }
        let base = language.split(separator: "-").first.map(String.init) ?? language
        return base == language ? language : "\(language),\(base)"
    }

    /// Скрипт пояса для страницы WebKit. Nil, если пояс как у Mac.
    var script: String? {
        zone.map { Self.source.replacingOccurrences(of: "__ZONE__", with: "\"\($0)\"") }
    }

    /// Поставить скрипт пояса в настройку нового WKWebView. Язык WebKit не меняется: Accept-Language его сеть
    /// всегда ставит из языков системы, даже поверх своих заголовков (_WKCustomHeaderFields, проверено). Язык
    /// в JS без заголовка дал бы сайту несостыковку, заметнее честного языка Mac.
    func install(in config: WKWebViewConfiguration) {
        install(in: config.userContentController)
    }

    func install(in controller: WKUserContentController) {
        guard let script else { return }
        controller.addUserScript(
            WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
    }

    /// Подмена. Функции-заменители выглядят как встроенные: Function.prototype.toString отвечает за них
    /// "[native code]". Время считается через сам Intl с нужным timeZone, так что переходы на летнее время верные.
    private static let source = #"""
    (() => {
      const TZ = __ZONE__;
      const native = new WeakMap();
      const fnToString = Function.prototype.toString;
      const asNative = (fn, name) => {
        native.set(fn, `function ${name}() {\n    [native code]\n}`);
        Object.defineProperty(fn, "name", { value: name, configurable: true });
        return fn;
      };
      const toString = asNative(function toString() {
        return native.has(this) ? native.get(this) : fnToString.call(this);
      }, "toString");
      // у заменителя та же length, что у встроенной функции: по ней тоже отличают подмену
      const put = (obj, key, fn) => {
        const old = obj[key];
        if (typeof old === "function") Object.defineProperty(fn, "length", { value: old.length, configurable: true });
        return Object.defineProperty(obj, key, { value: asNative(fn, key), writable: true, configurable: true, enumerable: false });
      };
      put(Function.prototype, "toString", toString);

      if (!TZ) return;
      const ODate = Date, OTF = Intl.DateTimeFormat;
      const time = ODate.prototype.getTime, setTime = ODate.prototype.setTime;
      const sysOffset = ODate.prototype.getTimezoneOffset;
      const dateLocale = { toLocaleString: ODate.prototype.toLocaleString, toLocaleDateString: ODate.prototype.toLocaleDateString,
                           toLocaleTimeString: ODate.prototype.toLocaleTimeString };

      // Intl.DateTimeFormat: без timeZone пояс выхода
      const DateTimeFormat = asNative(function DateTimeFormat(locales, options) {
        const opts = options === undefined ? {} : Object(options);
        const merged = Object.assign({}, opts);
        if (TZ && opts.timeZone === undefined) merged.timeZone = TZ;
        return Reflect.construct(OTF, [locales, merged], new.target || DateTimeFormat);
      }, "DateTimeFormat");
      Object.defineProperty(DateTimeFormat, "prototype", { value: OTF.prototype });
      Object.defineProperty(DateTimeFormat, "length", { value: 0 });
      Object.defineProperty(DateTimeFormat, "supportedLocalesOf", { value: OTF.supportedLocalesOf, writable: true, configurable: true });
      Object.defineProperty(OTF.prototype, "constructor", { value: DateTimeFormat, writable: true, configurable: true });
      Object.defineProperty(Intl, "DateTimeFormat", { value: DateTimeFormat, writable: true, configurable: true, enumerable: false });

      for (const key of Object.keys(dateLocale)) {
        put(ODate.prototype, key, function (locales, options) {
          const opts = Object.assign({}, options === undefined ? {} : Object(options));
          if (TZ && opts.timeZone === undefined) opts.timeZone = TZ;
          return dateLocale[key].call(this, locales, opts);
        });
      }

      const parts = new OTF("en-US", { timeZone: TZ, hourCycle: "h23", year: "numeric", month: "numeric", day: "numeric",
                                      hour: "numeric", minute: "numeric", second: "numeric", era: "short" });
      // смещение как у getTimezoneOffset: UTC минус местное, в минутах
      const offsetAt = (t) => {
        if (!Number.isFinite(t)) return NaN;
        const p = {};
        for (const part of parts.formatToParts(new ODate(t))) p[part.type] = part.value;
        const year = p.era === "BC" || p.era === "B" ? 1 - Number(p.year) : Number(p.year);
        const local = new ODate(0);
        local.setUTCFullYear(year, Number(p.month) - 1, Number(p.day));
        local.setUTCHours(Number(p.hour) % 24, Number(p.minute), Number(p.second), 0);
        return (t - (((t % 1000) + 1000) % 1000) - time.call(local)) / 60000;
      };
      // местное время пояса выхода -> UTC: смещение берется в найденной точке, второй проход для перехода часов
      const fromLocal = (local) => {
        if (!Number.isFinite(local)) return NaN;
        const first = local + offsetAt(local) * 60000;
        return local + offsetAt(first) * 60000;
      };
      const shifted = (date) => { const t = time.call(date); return new ODate(t - offsetAt(t) * 60000); };

      put(ODate.prototype, "getTimezoneOffset", function getTimezoneOffset() { return offsetAt(time.call(this)); });
      for (const unit of ["FullYear", "Month", "Date", "Day", "Hours", "Minutes", "Seconds", "Milliseconds"]) {
        const utc = ODate.prototype["getUTC" + unit];
        put(ODate.prototype, "get" + unit, function () {
          return Number.isNaN(time.call(this)) ? NaN : utc.call(shifted(this));
        });
      }
      put(ODate.prototype, "getYear", function getYear() { return this.getFullYear() - 1900; });
      put(ODate.prototype, "setYear", function setYear(year) {
        const y = Number(year);
        return this.setFullYear(Number.isInteger(y) && y >= 0 && y <= 99 ? 1900 + y : y);
      });
      for (const unit of ["FullYear", "Month", "Date", "Hours", "Minutes", "Seconds", "Milliseconds"]) {
        const utc = ODate.prototype["setUTC" + unit];
        put(ODate.prototype, "set" + unit, function (...args) {
          let t = time.call(this);
          if (Number.isNaN(t)) { if (unit !== "FullYear") return NaN; t = fromLocal(0); }
          const local = new ODate(t - offsetAt(t) * 60000);
          utc.apply(local, args);
          return setTime.call(this, fromLocal(time.call(local)));
        });
      }

      const longName = new OTF("en-US", { timeZone: TZ, timeZoneName: "long" });
      const pad = (n, w = 2) => String(Math.abs(n)).padStart(w, "0");
      const days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
      const months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
      const datePart = (d) => {
        const s = shifted(d), y = s.getUTCFullYear();
        return `${days[s.getUTCDay()]} ${months[s.getUTCMonth()]} ${pad(s.getUTCDate())} ${y < 0 ? "-" + pad(y, 6) : pad(y, 4)}`;
      };
      const timePart = (d) => {
        const s = shifted(d), off = -offsetAt(time.call(d));
        const name = longName.formatToParts(d).find((p) => p.type === "timeZoneName");
        return `${pad(s.getUTCHours())}:${pad(s.getUTCMinutes())}:${pad(s.getUTCSeconds())} GMT${off < 0 ? "-" : "+"}` +
          `${pad(Math.trunc(Math.abs(off) / 60))}${pad(Math.abs(off) % 60)}` + (name ? ` (${name.value})` : "");
      };
      const invalid = (d) => Number.isNaN(time.call(d));
      put(ODate.prototype, "toString", function toString() { return invalid(this) ? "Invalid Date" : `${datePart(this)} ${timePart(this)}`; });
      put(ODate.prototype, "toDateString", function toDateString() { return invalid(this) ? "Invalid Date" : datePart(this); });
      put(ODate.prototype, "toTimeString", function toTimeString() { return invalid(this) ? "Invalid Date" : timePart(this); });

      // строки без пояса ("2026-01-02T10:00", "Jan 2 2026 10:00") Date читает как местное время Mac: пересчет в пояс
      // выхода. Только дата в ISO и строки с Z, GMT, UTC, зоной США (EST, PDT) или смещением после времени остаются
      // как есть. Смещение считается только после времени или пробела: "01-02-2026" не смещение -2026
      const explicit = /(\dZ|\b(?:GMT|UTC|UT|[ECMP][SD]T)\b(?:\s*[+-]\d{2}:?\d{2})?|\d:\d{2}(?::\d{2}(?:\.\d+)?)?\s*[+-]\d{2}:?\d{2}|\s[+-]\d{4})\s*(\(.*\))?\s*$/i;
      const parseLocal = (text) => {
        const t = ODate.parse(text);
        const s = String(text).trim();
        if (Number.isNaN(t) || explicit.test(s) || /^\d{4}(-\d{2}(-\d{2})?)?$/.test(s)) return t;
        return fromLocal(t - sysOffset.call(new ODate(t)) * 60000);
      };
      const FakeDate = asNative(function Date(...args) {
        if (!new.target) return FakeDate.prototype.toString.call(new ODate());
        if (args.length >= 2) {
          const [y, m, d = 1, h = 0, mi = 0, s = 0, ms = 0] = args.map(Number);
          return Reflect.construct(ODate, [fromLocal(ODate.UTC(y, m, d, h, mi, s, ms))], new.target);
        }
        if (args.length === 1 && typeof args[0] === "string") return Reflect.construct(ODate, [parseLocal(args[0])], new.target);
        return Reflect.construct(ODate, args, new.target);
      }, "Date");
      Object.defineProperty(FakeDate, "prototype", { value: ODate.prototype });
      Object.defineProperty(FakeDate, "length", { value: 7 });
      for (const key of ["now", "UTC"]) Object.defineProperty(FakeDate, key, { value: ODate[key], writable: true, configurable: true });
      put(FakeDate, "parse", function (text) { return parseLocal(text); });
      Object.defineProperty(ODate.prototype, "constructor", { value: FakeDate, writable: true, configurable: true });
      Object.defineProperty(globalThis, "Date", { value: FakeDate, writable: true, configurable: true, enumerable: false });
    })();
    """#
}
