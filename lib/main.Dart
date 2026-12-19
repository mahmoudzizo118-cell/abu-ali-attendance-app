import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final controller = AttendanceController();
  await controller.load();
  runApp(AbuAliAttendanceApp(controller: controller));
}

// ============================================================
// الإعدادات الافتراضية
// ============================================================
class AppConfig {
  static const String stationName = 'مركز خدمات محطة أبو علي';
  static const String defaultScriptUrl = '';
  static const String defaultApiToken = 'ABU_ALI_2026';

  static const List<AdminAccount> defaultAdmins = [
    AdminAccount(name: 'أحمد مصطفى', title: 'مدير المركز', pin: '2222'),
    AdminAccount(name: 'محمود زينهم', title: 'المالك', pin: '3333'),
  ];

  // قائمة ابتدائية — عدّل الأسماء والأكواد والمواعيد من لوحة الإدارة أو من الشيت
  static const List<Employee> defaultEmployees = [
    Employee(
      id: 'emp_1',
      name: 'موظف 1',
      pin: '1001',
      shiftStart: '09:00',
      shiftEnd: '18:00',
      graceMinutes: 15,
    ),
    Employee(
      id: 'emp_2',
      name: 'موظف 2',
      pin: '1002',
      shiftStart: '09:00',
      shiftEnd: '18:00',
      graceMinutes: 15,
    ),
    Employee(
      id: 'emp_3',
      name: 'موظف 3',
      pin: '1003',
      shiftStart: '09:00',
      shiftEnd: '18:00',
      graceMinutes: 15,
    ),
    Employee(
      id: 'emp_4',
      name: 'موظف 4',
      pin: '1004',
      shiftStart: '09:00',
      shiftEnd: '18:00',
      graceMinutes: 15,
    ),
    Employee(
      id: 'emp_5',
      name: 'موظف 5',
      pin: '1005',
      shiftStart: '09:00',
      shiftEnd: '18:00',
      graceMinutes: 15,
    ),
  ];
}

// ============================================================
// دوال مساعدة (الأرقام العربية + الوقت + حساب المسافة)
// ============================================================
String normalizeDigits(String raw) {
  const arabicDigits = '٠١٢٣٤٥٦٧٨٩';
  final buf = StringBuffer();
  for (final ch in raw.trim().split('')) {
    final idx = arabicDigits.indexOf(ch);
    if (idx != -1) {
      buf.write(idx);
    } else if (ch == '٫') {
      buf.write('.');
    } else if (ch == ',' || ch == '٬' || ch == ' ') {
      continue;
    } else {
      buf.write(ch);
    }
  }
  return buf.toString();
}

double parseNum(String raw) => double.tryParse(normalizeDigits(raw)) ?? 0;

String todayKey() {
  final n = DateTime.now();
  return '${n.year.toString().padLeft(4, '0')}-${n.month.toString().padLeft(2, '0')}-${n.day.toString().padLeft(2, '0')}';
}

String nowTimeText() {
  final n = DateTime.now();
  return '${n.hour.toString().padLeft(2, '0')}:${n.minute.toString().padLeft(2, '0')}';
}

String arabicDayName() {
  const names = <int, String>{
    DateTime.saturday: 'السبت',
    DateTime.sunday: 'الأحد',
    DateTime.monday: 'الإثنين',
    DateTime.tuesday: 'الثلاثاء',
    DateTime.wednesday: 'الأربعاء',
    DateTime.thursday: 'الخميس',
    DateTime.friday: 'الجمعة',
  };
  return names[DateTime.now().weekday] ?? '';
}

String makeId(String prefix) =>
    '$prefix-${DateTime.now().millisecondsSinceEpoch}';

int parseTimeMinutes(String hhmm) {
  final clean = normalizeDigits(hhmm).replaceAll(':', ' ');
  final parts = clean.split(RegExp(r'\s+')).where((e) => e.isNotEmpty).toList();
  if (parts.length < 2) return -1;
  final h = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  if (h == null || m == null || h < 0 || h > 23 || m < 0 || m > 59) return -1;
  return h * 60 + m;
}

int calcLateMinutes(String checkInHHMM, String shiftStartHHMM, int graceMin) {
  final inMin = parseTimeMinutes(checkInHHMM);
  final startMin = parseTimeMinutes(shiftStartHHMM);
  if (inMin < 0 || startMin < 0) return 0;
  if (inMin > startMin + graceMin) {
    return inMin - startMin;
  }
  return 0;
}

double calcWorkedHours(
  String checkInHHMM,
  String checkOutHHMM,
  int inMs,
  int outMs,
) {
  if (inMs > 0 && outMs > inMs) {
    return (outMs - inMs) / 3600000.0;
  }
  final s = parseTimeMinutes(checkInHHMM);
  final e = parseTimeMinutes(checkOutHHMM);
  if (s < 0 || e < 0) return 0;
  final diff = e >= s ? (e - s) : (e + 1440 - s);
  return diff / 60.0;
}

double haversineMeters(
  double lat1,
  double lng1,
  double lat2,
  double lng2,
) {
  const r = 6371000.0;
  double rad(double deg) => deg * math.pi / 180.0;
  final dLat = rad(lat2 - lat1);
  final dLng = rad(lng2 - lng1);
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(rad(lat1)) *
          math.cos(rad(lat2)) *
          math.sin(dLng / 2) *
          math.sin(dLng / 2);
  final c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
  return r * c;
}

// ============================================================
// جسر النظام الأصلي (GPS + معرّف الجهاز + كشف الموقع الوهمي)
// ============================================================
class LocationResult {
  final bool ok;
  final String error;
  final double lat;
  final double lng;
  final double accuracy;
  final bool isMock;

  const LocationResult({
    required this.ok,
    this.error = '',
    this.lat = 0,
    this.lng = 0,
    this.accuracy = 0,
    this.isMock = false,
  });

  String get errorMessage {
    switch (error) {
      case 'permission_denied':
        return 'تم رفض إذن الموقع. فعّل صلاحية الموقع للتطبيق من إعدادات التليفون.';
      case 'gps_disabled':
        return 'خدمة الموقع (GPS) مغلقة. افتح الموقع وحاول مجدداً.';
      case 'timeout':
        return 'تعذّر التقاط إشارة GPS الآن. حاول بالقرب من مكان مفتوح.';
      case 'busy':
        return 'جاري تحديد الموقع بالفعل، انتظر لحظة.';
      default:
        return 'تعذّر قراءة الموقع الجغرافي.';
    }
  }
}

class DeviceBridge {
  static const MethodChannel _channel =
      MethodChannel('com.abuali.attendance/device');

  static Future<String> getDeviceId() async {
    try {
      final res = await _channel.invokeMethod<String>('getDeviceId');
      return (res ?? '').trim();
    } catch (_) {
      return '';
    }
  }

  static Future<LocationResult> getLocation() async {
    try {
      final raw = await _channel.invokeMethod>(
        'getLocation',
      );
      if (raw == null) {
        return const LocationResult(ok: false, error: 'unavailable');
      }
      final ok = raw['ok'] == true;
      if (!ok) {
        return LocationResult(
          ok: false,
          error: (raw['error'] ?? 'unavailable').toString(),
        );
      }
      return LocationResult(
        ok: true,
        lat: (raw['lat'] as num?)?.toDouble() ?? 0,
        lng: (raw['lng'] as num?)?.toDouble() ?? 0,
        accuracy: (raw['accuracy'] as num?)?.toDouble() ?? 0,
        isMock: raw['isMock'] == true,
      );
    } catch (_) {
      return const LocationResult(ok: false, error: 'unavailable');
    }
  }
}

// ============================================================
// نماذج البيانات
// ============================================================
class AdminAccount {
  final String name;
  final String title;
  final String pin;
  const AdminAccount({
    required this.name,
    required this.title,
    required this.pin,
  });
}

class Employee {
  final String id;
  final String name;
  final String pin;
  final String shiftStart;
  final String shiftEnd;
  final int graceMinutes;
  final String boundDeviceId;

  const Employee({
    required this.id,
    required this.name,
    required this.pin,
    required this.shiftStart,
    required this.shiftEnd,
    this.graceMinutes = 15,
    this.boundDeviceId = '',
  });

  Employee copyWith({
    String? name,
    String? pin,
    String? shiftStart,
    String? shiftEnd,
    int? graceMinutes,
    String? boundDeviceId,
  }) =>
      Employee(
        id: id,
        name: name ?? this.name,
        pin: pin ?? this.pin,
        shiftStart: shiftStart ?? this.shiftStart,
        shiftEnd: shiftEnd ?? this.shiftEnd,
        graceMinutes: graceMinutes ?? this.graceMinutes,
        boundDeviceId: boundDeviceId ?? this.boundDeviceId,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'pin': pin,
        'shiftStart': shiftStart,
        'shiftEnd': shiftEnd,
        'graceMinutes': graceMinutes,
        'boundDeviceId': boundDeviceId,
      };

  factory Employee.fromJson(Map<String, dynamic> j) => Employee(
        id: (j['id'] ?? makeId('emp')).toString(),
        name: (j['name'] ?? '').toString(),
        pin: normalizeDigits((j['pin'] ?? '').toString()),
        shiftStart: normalizeDigits((j['shiftStart'] ?? '09:00').toString()),
        shiftEnd: normalizeDigits((j['shiftEnd'] ?? '18:00').toString()),
        graceMinutes: parseNum((j['graceMinutes'] ?? '15').toString()).round(),
        boundDeviceId: (j['boundDeviceId'] ?? '').toString().trim(),
      );
}

class AttendanceRecord {
  final String id;
  final String date;
  final String employeeId;
  final String employeeName;
  final String checkInTime;
  final String checkOutTime;
  final int checkInMs;
  final int checkOutMs;
  final double workedHours;
  final String status; // حاضر | متأخر | إجازة | انصرف
  final int lateMinutes;
  final String method; // center | personal | manual
  final String deviceId;
  final double lat;
  final double lng;
  final double distanceMeters;
  final double accuracyMeters;
  final String note;

  const AttendanceRecord({
    required this.id,
    required this.date,
    required this.employeeId,
    required this.employeeName,
    this.checkInTime = '',
    this.checkOutTime = '',
    this.checkInMs = 0,
    this.checkOutMs = 0,
    this.workedHours = 0,
    this.status = 'حاضر',
    this.lateMinutes = 0,
    this.method = 'center',
    this.deviceId = '',
    this.lat = 0,
    this.lng = 0,
    this.distanceMeters = 0,
    this.accuracyMeters = 0,
    this.note = '',
  });

  AttendanceRecord copyWith({
    String? checkInTime,
    String? checkOutTime,
    int? checkInMs,
    int? checkOutMs,
    double? workedHours,
    String? status,
    int? lateMinutes,
    String? method,
    String? note,
  }) =>
      AttendanceRecord(
        id: id,
        date: date,
        employeeId: employeeId,
        employeeName: employeeName,
        checkInTime: checkInTime ?? this.checkInTime,
        checkOutTime: checkOutTime ?? this.checkOutTime,
        checkInMs: checkInMs ?? this.checkInMs,
        checkOutMs: checkOutMs ?? this.checkOutMs,
        workedHours: workedHours ?? this.workedHours,
        status: status ?? this.status,
        lateMinutes: lateMinutes ?? this.lateMinutes,
        method: method ?? this.method,
        deviceId: deviceId,
        lat: lat,
        lng: lng,
        distanceMeters: distanceMeters,
        accuracyMeters: accuracyMeters,
        note: note ?? this.note,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'date': date,
        'employeeId': employeeId,
        'employeeName': employeeName,
        'checkInTime': checkInTime,
        'checkOutTime': checkOutTime,
        'checkInMs': checkInMs,
        'checkOutMs': checkOutMs,
        'workedHours': double.parse(workedHours.toStringAsFixed(2)),
        'status': status,
        'lateMinutes': lateMinutes,
        'method': method,
        'deviceId': deviceId,
        'lat': lat,
        'lng': lng,
        'distanceMeters': distanceMeters.round(),
        'accuracyMeters': accuracyMeters.round(),
        'note': note,
      };

  factory AttendanceRecord.fromJson(Map<String, dynamic> j) => AttendanceRecord(
        id: (j['id'] ?? makeId('ATT')).toString(),
        date: (j['date'] ?? todayKey()).toString(),
        employeeId: (j['employeeId'] ?? '').toString(),
        employeeName: (j['employeeName'] ?? '').toString(),
        checkInTime: (j['checkInTime'] ?? '').toString(),
        checkOutTime: (j['checkOutTime'] ?? '').toString(),
        checkInMs: parseNum((j['checkInMs'] ?? '0').toString()).round(),
        checkOutMs: parseNum((j['checkOutMs'] ?? '0').toString()).round(),
        workedHours: parseNum((j['workedHours'] ?? '0').toString()),
        status: (j['status'] ?? 'حاضر').toString(),
        lateMinutes: parseNum((j['lateMinutes'] ?? '0').toString()).round(),
        method: (j['method'] ?? 'center').toString(),
        deviceId: (j['deviceId'] ?? '').toString(),
        lat: parseNum((j['lat'] ?? '0').toString()),
        lng: parseNum((j['lng'] ?? '0').toString()),
        distanceMeters: parseNum((j['distanceMeters'] ?? '0').toString()),
        accuracyMeters: parseNum((j['accuracyMeters'] ?? '0').toString()),
        note: (j['note'] ?? '').toString(),
      );
}

class StationConfig {
  final double lat;
  final double lng;
  final double allowedRadiusMeters;
  final double maxAccuracyMeters;
  final bool requireGpsOnCenter;

  const StationConfig({
    this.lat = 0,
    this.lng = 0,
    this.allowedRadiusMeters = 100,
    this.maxAccuracyMeters = 150,
    this.requireGpsOnCenter = false,
  });

  bool get hasCoords => lat != 0 || lng != 0;

  StationConfig copyWith({
    double? lat,
    double? lng,
    double? allowedRadiusMeters,
    double? maxAccuracyMeters,
    bool? requireGpsOnCenter,
  }) =>
      StationConfig(
        lat: lat ?? this.lat,
        lng: lng ?? this.lng,
        allowedRadiusMeters: allowedRadiusMeters ?? this.allowedRadiusMeters,
        maxAccuracyMeters: maxAccuracyMeters ?? this.maxAccuracyMeters,
        requireGpsOnCenter: requireGpsOnCenter ?? this.requireGpsOnCenter,
      );

  Map<String, dynamic> toJson() => {
        'lat': lat,
        'lng': lng,
        'allowedRadiusMeters': allowedRadiusMeters,
        'maxAccuracyMeters': maxAccuracyMeters,
        'requireGpsOnCenter': requireGpsOnCenter,
      };

  factory StationConfig.fromJson(Map<String, dynamic> j) => StationConfig(
        lat: parseNum((j['lat'] ?? '0').toString()),
        lng: parseNum((j['lng'] ?? '0').toString()),
        allowedRadiusMeters:
            parseNum((j['allowedRadiusMeters'] ?? '100').toString()) > 0
                ? parseNum((j['allowedRadiusMeters'] ?? '100').toString())
                : 100,
        maxAccuracyMeters:
            parseNum((j['maxAccuracyMeters'] ?? '150').toString()) > 0
                ? parseNum((j['maxAccuracyMeters'] ?? '150').toString())
                : 150,
        requireGpsOnCenter: j['requireGpsOnCenter'] == true,
      );
}

// ============================================================
// خدمة التخزين والربط مع Google Sheets (مع طابور Offline)
// ============================================================
class SyncService {
  final SharedPreferencesAsync _prefs = SharedPreferencesAsync();

  static const String _kScriptUrl = 'att_script_url';
  static const String _kApiToken = 'att_api_token';
  static const String _kQueue = 'att_pending_queue';
  static const String _kDeviceMode = 'att_device_mode'; // '' | center | personal
  static const String _kBoundEmpId = 'att_bound_emp_id';
  static const String _kEmployees = 'att_employees';
  static const String _kStationCfg = 'att_station_cfg';

  Future<String> getScriptUrl() async =>
      (await _prefs.getString(_kScriptUrl)) ?? AppConfig.defaultScriptUrl;

  Future<String> getApiToken() async {
    final s = await _prefs.getString(_kApiToken);
    if (s == null || s.trim().isEmpty) return AppConfig.defaultApiToken;
    return s;
  }

  Future<void> saveConnection(String url, String token) async {
    await _prefs.setString(_kScriptUrl, url.trim());
    await _prefs.setString(
      _kApiToken,
      token.trim().isEmpty ? AppConfig.defaultApiToken : token.trim(),
    );
  }

  Future<String> getDeviceMode() async =>
      (await _prefs.getString(_kDeviceMode)) ?? '';

  Future<void> setDeviceMode(String mode) async =>
      _prefs.setString(_kDeviceMode, mode);

  Future<String> getBoundEmployeeId() async =>
      (await _prefs.getString(_kBoundEmpId)) ?? '';

  Future<void> setBoundEmployeeId(String id) async =>
      _prefs.setString(_kBoundEmpId, id);

  Future<void> saveJsonList(String key, List> rows) async {
    await _prefs.setStringList(key, rows.map((e) => jsonEncode(e)).toList());
  }

  Future<List>> loadJsonList(String key) async {
    final raw = (await _prefs.getStringList(key)) ?? <String>[];
    final out = >[];
    for (final s in raw) {
      try {
        final d = jsonDecode(s);
        if (d is Map<String, dynamic>) out.add(d);
      } catch (_) {}
    }
    return out;
  }

  Future<void> saveStationConfig(StationConfig cfg) async {
    await _prefs.setString(_kStationCfg, jsonEncode(cfg.toJson()));
  }

  Future<StationConfig> loadStationConfig() async {
    final raw = await _prefs.getString(_kStationCfg);
    if (raw == null || raw.isEmpty) return const StationConfig();
    try {
      final d = jsonDecode(raw);
      if (d is Map<String, dynamic>) return StationConfig.fromJson(d);
    } catch (_) {}
    return const StationConfig();
  }

  Future<void> saveEmployees(List<Employee> list) async {
    await saveJsonList(_kEmployees, list.map((e) => e.toJson()).toList());
  }

  Future<List<Employee>> loadEmployees() async {
    final rows = await loadJsonList(_kEmployees);
    if (rows.isEmpty) return List<Employee>.from(AppConfig.defaultEmployees);
    return rows.map(Employee.fromJson).toList();
  }

  Future<List<String>> getPendingQueue() async =>
      (await _prefs.getStringList(_kQueue)) ?? <String>[];

  Future<void> _setPendingQueue(List<String> items) async =>
      _prefs.setStringList(_kQueue, items);

  Future<http.Response> _postToAppsScript(
    String url,
    Map<String, dynamic> body,
  ) async {
    final uri = Uri.parse(url);
    final client = http.Client();
    try {
      final req = http.Request('POST', uri)
        ..followRedirects = false
        ..headers['Content-Type'] = 'text/plain;charset=utf-8'
        ..body = jsonEncode(body);
      final streamed =
          await client.send(req).timeout(const Duration(seconds: 15));
      final res = await http.Response.fromStream(streamed);
      if ((res.statusCode == 301 ||
              res.statusCode == 302 ||
              res.statusCode == 303) &&
          res.headers['location'] != null) {
        return await client
            .get(Uri.parse(res.headers['location']!))
            .timeout(const Duration(seconds: 15));
      }
      return res;
    } finally {
      client.close();
    }
  }

  bool _isSuccess(http.Response res) {
    if (res.statusCode < 200 || res.statusCode >= 300) return false;
    final body = res.body.trim();
    if (body.isEmpty) return true;
    try {
      final d = jsonDecode(body);
      if (d is Map<String, dynamic> && d.containsKey('ok')) {
        return d['ok'] == true;
      }
      return true;
    } catch (_) {
      return !body.toLowerCase().contains('error');
    }
  }

  Future<bool> sendOrQueue(String action, Map<String, dynamic> payload) async {
    final url = await getScriptUrl();
    final token = await getApiToken();
    final envelope = <String, dynamic>{
      'token': token,
      'action': action,
      'payload': payload,
    };

    if (url.trim().isEmpty) {
      final q = await getPendingQueue();
      q.add(jsonEncode(envelope));
      await _setPendingQueue(q);
      return false;
    }

    try {
      final res = await _postToAppsScript(url, envelope);
      if (_isSuccess(res)) return true;
    } catch (_) {}

    final q = await getPendingQueue();
    q.add(jsonEncode(envelope));
    await _setPendingQueue(q);
    return false;
  }

  Future<int> flushQueue() async {
    final url = await getScriptUrl();
    if (url.trim().isEmpty) return 0;
    final token = await getApiToken();
    final q = await getPendingQueue();
    if (q.isEmpty) return 0;

    final remaining = <String>[];
    var synced = 0;
    for (final raw in q) {
      try {
        final d = jsonDecode(raw);
        if (d is! Map<String, dynamic>) continue;
        d['token'] = token;
        final res = await _postToAppsScript(url, d);
        if (_isSuccess(res)) {
          synced++;
        } else {
          remaining.add(raw);
        }
      } catch (_) {
        remaining.add(raw);
      }
    }
    await _setPendingQueue(remaining);
    return synced;
  }

  Future?> fetchBootstrap(String dateKey) async {
    final url = await getScriptUrl();
    if (url.trim().isEmpty) return null;
    final token = await getApiToken();
    final sep = url.contains('?') ? '&' : '?';
    final uri = Uri.parse(
      '$url${sep}action=attendanceBootstrap'
      '&date=${Uri.encodeQueryComponent(dateKey)}'
      '&token=${Uri.encodeQueryComponent(token)}',
    );
    try {
      final res = await http.get(uri).timeout(const Duration(seconds: 15));
      if (res.statusCode < 200 || res.statusCode >= 300) return null;
      final d = jsonDecode(res.body);
      if (d is Map<String, dynamic> && d['ok'] == true) return d;
    } catch (_) {}
    return null;
  }
}

// ============================================================
// مدير حالة التطبيق
// ============================================================
class AttendanceController extends ChangeNotifier {
  final SyncService sync = SyncService();

  String deviceId = '';
  String deviceMode = ''; // '' | center | personal
  String boundEmployeeId = '';
  String scriptUrl = '';
  String apiToken = AppConfig.defaultApiToken;
  int pendingCount = 0;
  bool isSyncing = false;
  bool isLocating = false;
  String dateKey = todayKey();

  StationConfig stationConfig = const StationConfig();
  List<Employee> employees = <Employee>[];
  List<AttendanceRecord> records = <AttendanceRecord>[];

  String get _recordsKey => 'att_records_$dateKey';

  Future<void> load() async {
    dateKey = todayKey();
    deviceId = await DeviceBridge.getDeviceId();
    deviceMode = await sync.getDeviceMode();
    boundEmployeeId = await sync.getBoundEmployeeId();
    scriptUrl = await sync.getScriptUrl();
    apiToken = await sync.getApiToken();
    pendingCount = (await sync.getPendingQueue()).length;
    stationConfig = await sync.loadStationConfig();
    employees = await sync.loadEmployees();
    records = (await sync.loadJsonList(_recordsKey))
        .map(AttendanceRecord.fromJson)
        .toList();
    notifyListeners();
  }

  Future<void> refreshDateIfChanged() async {
    if (todayKey() != dateKey) {
      dateKey = todayKey();
      records = (await sync.loadJsonList(_recordsKey))
          .map(AttendanceRecord.fromJson)
          .toList();
      notifyListeners();
    }
  }

  AdminAccount? verifyAdminPin(String rawPin) {
    final p = normalizeDigits(rawPin);
    for (final a in AppConfig.defaultAdmins) {
      if (a.pin == p) return a;
    }
    return null;
  }

  Employee? findEmployee(String id) {
    for (final e in employees) {
      if (e.id == id) return e;
    }
    return null;
  }

  AttendanceRecord? todayRecordFor(String employeeId) {
    for (final r in records) {
      if (r.date == dateKey && r.employeeId == employeeId) return r;
    }
    return null;
  }

  Future<void> setCenterMode() async {
    deviceMode = 'center';
    boundEmployeeId = '';
    await sync.setDeviceMode('center');
    await sync.setBoundEmployeeId('');
    notifyListeners();
  }

  Future<String?> bindPersonalEmployee(Employee emp, String pin) async {
    if (normalizeDigits(pin) != normalizeDigits(emp.pin)) {
      return 'كود PIN غير صحيح.';
    }
    if (emp.boundDeviceId.isNotEmpty &&
        deviceId.isNotEmpty &&
        emp.boundDeviceId != deviceId) {
      return 'هذا الحساب مرتبط بجهاز آخر بالفعل. اطلب من الإدارة فك ربط الجهاز.';
    }
    final updated = emp.copyWith(
      boundDeviceId: deviceId.isNotEmpty ? deviceId : emp.boundDeviceId,
    );
    _replaceEmployeeLocal(updated);
    await sync.saveEmployees(employees);
    deviceMode = 'personal';
    boundEmployeeId = emp.id;
    await sync.setDeviceMode('personal');
    await sync.setBoundEmployeeId(emp.id);
    if (deviceId.isNotEmpty) {
      await sync.sendOrQueue('bindDevice', {
        'employeeId': emp.id,
        'employeeName': emp.name,
        'deviceId': deviceId,
      });
      pendingCount = (await sync.getPendingQueue()).length;
    }
    notifyListeners();
    return null;
  }

  Future<void> resetDeviceMode() async {
    deviceMode = '';
    boundEmployeeId = '';
    await sync.setDeviceMode('');
    await sync.setBoundEmployeeId('');
    notifyListeners();
  }

  void _replaceEmployeeLocal(Employee updated) {
    final idx = employees.indexWhere((e) => e.id == updated.id);
    if (idx != -1) {
      employees[idx] = updated;
    } else {
      employees.add(updated);
    }
  }

  Future<void> saveConnection(String url, String token) async {
    await sync.saveConnection(url, token);
    scriptUrl = await sync.getScriptUrl();
    apiToken = await sync.getApiToken();
    notifyListeners();
  }

  Future<void> saveStationConfig(StationConfig cfg) async {
    stationConfig = cfg;
    await sync.saveStationConfig(cfg);
    await sync.sendOrQueue('saveStationConfig', cfg.toJson());
    pendingCount = (await sync.getPendingQueue()).length;
    notifyListeners();
  }

  Future<void> saveEmployee(Employee emp) async {
    _replaceEmployeeLocal(emp);
    await sync.saveEmployees(employees);
    await sync.sendOrQueue('saveEmployee', emp.toJson());
    pendingCount = (await sync.getPendingQueue()).length;
    notifyListeners();
  }

  Future<void> unbindEmployeeDevice(Employee emp) async {
    final updated = emp.copyWith(boundDeviceId: '');
    _replaceEmployeeLocal(updated);
    await sync.saveEmployees(employees);
    if (boundEmployeeId == emp.id && deviceMode == 'personal') {
      boundEmployeeId = '';
      deviceMode = '';
      await sync.setBoundEmployeeId('');
      await sync.setDeviceMode('');
    }
    await sync.sendOrQueue('unbindDevice', {
      'employeeId': emp.id,
      'employeeName': emp.name,
    });
    pendingCount = (await sync.getPendingQueue()).length;
    notifyListeners();
  }

  Future<String> captureStationLocation() async {
    isLocating = true;
    notifyListeners();
    try {
      final loc = await DeviceBridge.getLocation();
      if (!loc.ok) return loc.errorMessage;
      if (loc.isMock) {
        return 'تم رصد موقع وهمي (Fake GPS). أوقفه أولاً قبل تثبيت موقع المحطة.';
      }
      final updated = stationConfig.copyWith(lat: loc.lat, lng: loc.lng);
      await saveStationConfig(updated);
      return 'تم تثبيت موقع المحطة بنجاح (دقة الإشارة: ${loc.accuracy.round()} م).';
    } finally {
      isLocating = false;
      notifyListeners();
    }
  }

  // التحقق الموحد من الحضور والانصراف للوضعين
  Future<String> punch({
    required Employee employee,
    required String rawPin,
    required bool isCheckIn,
    required String method, // center | personal
  }) async {
    await refreshDateIfChanged();
    if (normalizeDigits(rawPin) != normalizeDigits(employee.pin)) {
      return 'كود PIN غير صحيح.';
    }

    if (method == 'personal') {
      if (employee.boundDeviceId.isNotEmpty &&
          deviceId.isNotEmpty &&
          employee.boundDeviceId != deviceId) {
        return 'هذا الحساب غير مرتبط بهذا التليفون.';
      }
    }

    final existing = todayRecordFor(employee.id);
    if (existing != null && existing.status == 'إجازة') {
      return 'أنت مسجّل إجازة اليوم. راجع الإدارة لو في تعديل.';
    }
    if (isCheckIn && existing != null && existing.checkInTime.isNotEmpty) {
      return 'تم تسجيل حضورك اليوم بالفعل الساعة ${existing.checkInTime}.';
    }
    if (!isCheckIn && (existing == null || existing.checkInTime.isEmpty)) {
      return 'لم يتم تسجيل حضور لك اليوم بعد.';
    }
    if (!isCheckIn && existing != null && existing.checkOutTime.isNotEmpty) {
      return 'تم تسجيل انصرافك اليوم بالفعل الساعة ${existing.checkOutTime}.';
    }

    final needGps = method == 'personal' || stationConfig.requireGpsOnCenter;
    double lat = 0;
    double lng = 0;
    double distance = 0;
    double accuracy = 0;

    if (needGps) {
      if (!stationConfig.hasCoords) {
        return 'لم يتم تثبيت إحداثيات محطة أبو علي بعد. اطلب من الإدارة تثبيتها من الإعدادات.';
      }
      isLocating = true;
      notifyListeners();
      LocationResult loc;
      try {
        loc = await DeviceBridge.getLocation();
      } finally {
        isLocating = false;
        notifyListeners();
      }

      if (!loc.ok) return loc.errorMessage;
      if (loc.isMock) {
        return 'تحذير: تم رصد تطبيق موقع وهمي (Fake GPS). أوقفه وحاول مجدداً.';
      }
      if (loc.accuracy > stationConfig.maxAccuracyMeters) {
        return 'دقة الـ GPS ضعيفة (${loc.accuracy.round()} م). تحرك لمكان أوضح وحاول مرة ثانية.';
      }
      distance = haversineMeters(
        loc.lat,
        loc.lng,
        stationConfig.lat,
        stationConfig.lng,
      );
      if (distance > stationConfig.allowedRadiusMeters) {
        return 'أنت خارج نطاق محطة أبو علي (${distance.round()} م — المسموح: ${stationConfig.allowedRadiusMeters.round()} م).';
      }
      lat = loc.lat;
      lng = loc.lng;
      accuracy = loc.accuracy;
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final nowText = nowTimeText();

    if (isCheckIn) {
      final lateMin = calcLateMinutes(
        nowText,
        employee.shiftStart,
        employee.graceMinutes,
      );
      final rec = AttendanceRecord(
        id: makeId('ATT'),
        date: dateKey,
        employeeId: employee.id,
        employeeName: employee.name,
        checkInTime: nowText,
        checkInMs: nowMs,
        status: lateMin > 0 ? 'متأخر' : 'حاضر',
        lateMinutes: lateMin,
        method: method,
        deviceId: deviceId,
        lat: lat,
        lng: lng,
        distanceMeters: distance,
        accuracyMeters: accuracy,
      );
      records.removeWhere((r) => r.date == dateKey && r.employeeId == employee.id);
      records.add(rec);
      await sync.saveJsonList(
        _recordsKey,
        records.map((e) => e.toJson()).toList(),
      );
      final synced = await sync.sendOrQueue('checkIn', rec.toJson());
      pendingCount = (await sync.getPendingQueue()).length;
      notifyListeners();
      final lateLabel = lateMin > 0 ? ' (تأخير $lateMin دقيقة)' : '';
      return 'تم تسجيل الحضور الساعة $nowText$lateLabel${synced ? ' — وتم الرفع للشيت.' : ' — محفوظ محلياً لحين توفر النت.'}';
    } else {
      final prev = existing!;
      final hours = calcWorkedHours(
        prev.checkInTime,
        nowText,
        prev.checkInMs,
        nowMs,
      );
      final updated = prev.copyWith(
        checkOutTime: nowText,
        checkOutMs: nowMs,
        workedHours: hours,
        status: 'انصرف',
      );
      final idx = records.indexWhere((r) => r.id == prev.id);
      if (idx != -1) {
        records[idx] = updated;
      } else {
        records.add(updated);
      }
      await sync.saveJsonList(
        _recordsKey,
        records.map((e) => e.toJson()).toList(),
      );
      final synced = await sync.sendOrQueue('checkOut', updated.toJson());
      pendingCount = (await sync.getPendingQueue()).length;
      notifyListeners();
      return 'تم تسجيل الانصراف الساعة $nowText (إجمالي: ${hours.toStringAsFixed(2)} ساعة)${synced ? ' — وتم الرفع للشيت.' : ' — محفوظ محلياً لحين توفر النت.'}';
    }
  }

  Future<void> adminSetLeave(Employee emp, String adminName) async {
    await refreshDateIfChanged();
    final existing = todayRecordFor(emp.id);
    if (existing != null && existing.status == 'إجازة') {
      records.removeWhere((r) => r.id == existing.id);
      await sync.saveJsonList(
        _recordsKey,
        records.map((e) => e.toJson()).toList(),
      );
      await sync.sendOrQueue('clearRecord', {
        'date': dateKey,
        'employeeId': emp.id,
        'admin': adminName,
      });
    } else {
      final rec = AttendanceRecord(
        id: makeId('ATT'),
        date: dateKey,
        employeeId: emp.id,
        employeeName: emp.name,
        status: 'إجازة',
        method: 'manual',
        note: 'بواسطة: $adminName',
      );
      records.removeWhere((r) => r.date == dateKey && r.employeeId == emp.id);
      records.add(rec);
      await sync.saveJsonList(
        _recordsKey,
        records.map((e) => e.toJson()).toList(),
      );
      await sync.sendOrQueue('markLeave', rec.toJson());
    }
    pendingCount = (await sync.getPendingQueue()).length;
    notifyListeners();
  }

  Future<void> adminManualSave({
    required Employee emp,
    required String checkInTime,
    required String checkOutTime,
    required String adminName,
  }) async {
    await refreshDateIfChanged();
    final inClean = normalizeDigits(checkInTime);
    final outClean = normalizeDigits(checkOutTime);
    final lateMin = inClean.isNotEmpty
        ? calcLateMinutes(inClean, emp.shiftStart, emp.graceMinutes)
        : 0;
    final hours = (inClean.isNotEmpty && outClean.isNotEmpty)
        ? calcWorkedHours(inClean, outClean, 0, 0)
        : 0.0;
    final status = outClean.isNotEmpty
        ? 'انصرف'
        : lateMin > 0
            ? 'متأخر'
            : 'حاضر';
    final rec = AttendanceRecord(
      id: todayRecordFor(emp.id)?.id ?? makeId('ATT'),
      date: dateKey,
      employeeId: emp.id,
      employeeName: emp.name,
      checkInTime: inClean,
      checkOutTime: outClean,
      workedHours: hours,
      status: status,
      lateMinutes: lateMin,
      method: 'manual',
      note: 'تعديل يدوي: $adminName',
    );
    records.removeWhere((r) => r.date == dateKey && r.employeeId == emp.id);
    records.add(rec);
    await sync.saveJsonList(
      _recordsKey,
      records.map((e) => e.toJson()).toList(),
    );
    await sync.sendOrQueue('manualEdit', rec.toJson());
    pendingCount = (await sync.getPendingQueue()).length;
    notifyListeners();
  }

  Future<String> syncNow() async {
    if (isSyncing) return 'جاري المزامنة بالفعل...';
    isSyncing = true;
    notifyListeners();
    try {
      if (scriptUrl.trim().isEmpty) {
        return 'أدخل رابط Google Apps Script من إعدادات الإدارة أولاً.';
      }
      final pushed = await sync.flushQueue();
      final boot = await sync.fetchBootstrap(dateKey);
      var pulled = false;
      if (boot != null) {
        if (boot['employees'] is List) {
          final list = (boot['employees'] as List)
              .whereType>()
              .map(Employee.fromJson)
              .where((e) => e.name.trim().isNotEmpty)
              .toList();
          if (list.isNotEmpty) {
            employees = list;
            await sync.saveEmployees(employees);
            pulled = true;
          }
        }
        if (boot['stationConfig'] is Map<String, dynamic>) {
          stationConfig = StationConfig.fromJson(
            boot['stationConfig'] as Map<String, dynamic>,
          );
          await sync.saveStationConfig(stationConfig);
          pulled = true;
        }
        if (boot['records'] is List) {
          final remoteRecs = (boot['records'] as List)
              .whereType>()
              .map(AttendanceRecord.fromJson)
              .toList();
          if (remoteRecs.isNotEmpty) {
            records = remoteRecs;
            await sync.saveJsonList(
              _recordsKey,
              records.map((e) => e.toJson()).toList(),
            );
            pulled = true;
          }
        }
      }
      pendingCount = (await sync.getPendingQueue()).length;
      if (pushed > 0 || pulled) {
        return 'تمت المزامنة: رُفع $pushed حركة${pulled ? ' وتم تحديث البيانات' : ''}.';
      }
      return pendingCount > 0
          ? 'يوجد $pendingCount حركة في الانتظار (تحقق من النت والرابط).'
          : 'البيانات متزامنة بالكامل.';
    } finally {
      isSyncing = false;
      notifyListeners();
    }
  }

  String buildAttendanceReport() {
    var present = 0;
    var late = 0;
    var left = 0;
    var leave = 0;
    var absent = 0;

    final buf = StringBuffer()
      ..writeln('تقرير الحضور والانصراف — ${AppConfig.stationName}')
      ..writeln('اليوم: ${arabicDayName()} | التاريخ: $dateKey')
      ..writeln('----------------------');

    for (final e in employees) {
      final r = todayRecordFor(e.id);
      if (r == null) {
        absent++;
        buf.writeln('• ${e.name}: لم يسجّل بعد');
      } else if (r.status == 'إجازة') {
        leave++;
        buf.writeln('• ${e.name}: إجازة');
      } else if (r.checkOutTime.isNotEmpty) {
        left++;
        buf.writeln(
          '• ${e.name}: حضور ${r.checkInTime} | انصراف ${r.checkOutTime} (${r.workedHours.toStringAsFixed(1)} س)${r.lateMinutes > 0 ? ' [تأخير ${r.lateMinutes} د]' : ''}',
        );
      } else if (r.lateMinutes > 0) {
        late++;
        buf.writeln('• ${e.name}: متأخر ${r.lateMinutes} د (حضور ${r.checkInTime})');
      } else {
        present++;
        buf.writeln('• ${e.name}: حاضر منذ ${r.checkInTime}');
      }
    }

    buf
      ..writeln('----------------------')
      ..writeln(
        'حاضر: $present | متأخر: $late | انصرف: $left | إجازة: $leave | لم يسجّل: $absent',
      );
    return buf.toString();
  }
}

// ============================================================
// التطبيق الرئيسي
// ============================================================
class AbuAliAttendanceApp extends StatelessWidget {
  final AttendanceController controller;
  const AbuAliAttendanceApp({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        Widget home;
        if (controller.deviceMode == 'center') {
          home = CenterKioskScreen(controller: controller);
        } else if (controller.deviceMode == 'personal' &&
            controller.boundEmployeeId.isNotEmpty) {
          home = PersonalEmployeeScreen(controller: controller);
        } else {
          home = SetupModeScreen(controller: controller);
        }
        return MaterialApp(
          debugShowCheckedModeBanner: false,
          title: 'حضور أبو علي',
          theme: ThemeData(
            useMaterial3: true,
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF0F3D5E),
            ),
            scaffoldBackgroundColor: const Color(0xFFF3F6F9),
          ),
          builder: (context, child) => Directionality(
            textDirection: TextDirection.rtl,
            child: child ?? const SizedBox.shrink(),
          ),
          home: home,
        );
      },
    );
  }
}

// ============================================================
// نوافذ مساعدة (PIN + إعدادات الربط الأولي)
// ============================================================
Future<String?> showPinDialog(
  BuildContext context, {
  required String title,
  String subtitle = '',
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _PinDialog(title: title, subtitle: subtitle),
  );
}

class _PinDialog extends StatefulWidget {
  final String title;
  final String subtitle;
  const _PinDialog({required this.title, this.subtitle = ''});

  @override
  State<_PinDialog> createState() => _PinDialogState();
}

class _PinDialogState extends State<_PinDialog> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.subtitle.isNotEmpty) ...[
            Text(widget.subtitle, style: const TextStyle(fontSize: 13)),
            const SizedBox(height: 10),
          ],
          TextField(
            controller: _ctrl,
            keyboardType: TextInputType.number,
            obscureText: true,
            maxLength: 6,
            autofocus: true,
            textAlign: TextAlign.center,
            decoration: const InputDecoration(
              labelText: 'أدخل رمز PIN',
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('إلغاء'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_ctrl.text.trim()),
          child: const Text('تأكيد'),
        ),
      ],
    );
  }
}

Future<void> openAdminIfAuthorized(
  BuildContext context,
  AttendanceController controller,
) async {
  final pin = await showPinDialog(
    context,
    title: 'دخول لوحة الإدارة',
    subtitle: 'خاص بأحمد مصطفى (مدير المركز) أو محمود زينهم (المالك)',
  );
  if (pin == null || !context.mounted) return;
  final admin = controller.verifyAdminPin(pin);
  if (admin == null) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('رمز PIN للإدارة غير صحيح')),
    );
    return;
  }
  await Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => AdminDashboardScreen(
        controller: controller,
        admin: admin,
      ),
    ),
  );
}

// ============================================================
// شاشة الإعداد الأولي: اختيار وضع الجهاز
// ============================================================
class SetupModeScreen extends StatelessWidget {
  final AttendanceController controller;
  const SetupModeScreen({super.key, required this.controller});

  Future<void> _pickPersonalEmployee(BuildContext context) async {
    final chosen = await showModalBottomSheet<Employee>(
      context: context,
      builder: (ctx) => ListView(
        padding: const EdgeInsets.all(14),
        children: [
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text(
              'اختر اسمك لربط هذا التليفون بحسابك:',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            ),
          ),
          for (final e in controller.employees)
            ListTile(
              leading: const CircleAvatar(child: Icon(Icons.person)),
              title: Text(e.name),
              subtitle: Text('الشيفت: ${e.shiftStart} - ${e.shiftEnd}'),
              trailing: e.boundDeviceId.isNotEmpty
                  ? const Icon(Icons.lock, size: 18, color: Colors.orange)
                  : null,
              onTap: () => Navigator.of(ctx).pop(e),
            ),
        ],
      ),
    );
    if (chosen == null || !context.mounted) return;
    final pin = await showPinDialog(
      context,
      title: 'ربط حساب: ${chosen.name}',
      subtitle: 'أدخل رمز PIN الخاص بك (الافتراضي لأول تجربة: ${chosen.pin})',
    );
    if (pin == null || !context.mounted) return;
    final err = await controller.bindPersonalEmployee(chosen, pin);
    if (!context.mounted) return;
    if (err != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF0F3D5E),
        foregroundColor: Colors.white,
        title: const Text('إعداد حضور أبو علي'),
        actions: [
          IconButton(
            tooltip: 'لوحة الإدارة / ربط الشيت',
            onPressed: () => openAdminIfAuthorized(context, controller),
            icon: const Icon(Icons.admin_panel_settings),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: const Color(0xFF0F3D5E),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              children: [
                const Icon(Icons.fingerprint, color: Colors.amber, size: 54),
                const SizedBox(height: 8),
                const Text(
                  AppConfig.stationName,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  'تطبيق الحضور والانصراف للعاملين',
                  style: TextStyle(color: Colors.white70),
                ),
              ],
            ),
          ),
          const SizedBox(height: 22),
          const Text(
            'اختر استخدام هذا التليفون:',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 12),
          Card(
            child: ListTile(
              contentPadding: const EdgeInsets.all(14),
              leading: const CircleAvatar(
                backgroundColor: Color(0xFF0F3D5E),
                foregroundColor: Colors.white,
                child: Icon(Icons.storefront),
              ),
              title: const Text(
                'تليفون المركز (جهاز مشترك)',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              subtitle: const Text(
                'كل موظف يسجّل حضوره وانصرافه من نفس الجهاز بكود PIN. يتطلب كود الإدارة للتفعيل.',
              ),
              trailing: const Icon(Icons.chevron_left),
              onTap: () async {
                final pin = await showPinDialog(
                  context,
                  title: 'تأكيد تفعيل تليفون المركز',
                  subtitle: 'أدخل كود الإدارة (أحمد مصطفى أو محمود زينهم)',
                );
                if (pin == null || !context.mounted) return;
                if (controller.verifyAdminPin(pin) == null) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('كود الإدارة غير صحيح')),
                  );
                  return;
                }
                await controller.setCenterMode();
              },
            ),
          ),
          const SizedBox(height: 10),
          Card(
            child: ListTile(
              contentPadding: const EdgeInsets.all(14),
              leading: const CircleAvatar(
                backgroundColor: Color(0xFF047857),
                foregroundColor: Colors.white,
                child: Icon(Icons.phone_android),
              ),
              title: const Text(
                'تليفون موظف شخصي (بصمة بالـ GPS)',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
              subtitle: const Text(
                'يُربط بموظف واحد وجهازه فقط، ولا يقبل البصمة إلا داخل نطاق محطة أبو علي.',
              ),
              trailing: const Icon(Icons.chevron_left),
              onTap: () => _pickPersonalEmployee(context),
            ),
          ),
          const SizedBox(height: 16),
          Text(
            controller.scriptUrl.isEmpty
                ? 'ملاحظة: يمكن للإدارة ربط Google Sheets وتثبيت موقع المحطة من أيقونة الإدارة بالأعلى.'
                : 'مرتبط بـ Google Sheets',
            style: const TextStyle(fontSize: 12, color: Colors.black54),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }
}

// ============================================================
// الوضع 1: شاشة تليفون المركز (كشك مشترك لجميع الموظفين)
// ============================================================
class CenterKioskScreen extends StatefulWidget {
  final AttendanceController controller;
  const CenterKioskScreen({super.key, required this.controller});

  @override
  State<CenterKioskScreen> createState() => _CenterKioskScreenState();
}

class _CenterKioskScreenState extends State<CenterKioskScreen> {
  Timer? _clockTimer;

  @override
  void initState() {
    super.initState();
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    super.dispose();
  }

  Future<void> _onEmployeeTap(Employee emp) async {
    final rec = widget.controller.todayRecordFor(emp.id);
    if (rec != null && rec.status == 'إجازة') {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${emp.name} مسجّل إجازة اليوم')),
      );
      return;
    }
    if (rec != null && rec.checkOutTime.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '${emp.name} أتم شيفت اليوم (${rec.checkInTime} - ${rec.checkOutTime})',
          ),
        ),
      );
      return;
    }
    final isCheckIn = rec == null || rec.checkInTime.isEmpty;
    final pin = await showPinDialog(
      context,
      title: isCheckIn ? 'تسجيل حضور: ${emp.name}' : 'تسجيل انصراف: ${emp.name}',
      subtitle: 'أدخل رمز PIN الخاص بك للتأكيد',
    );
    if (pin == null || !mounted) return;
    final msg = await widget.controller.punch(
      employee: emp,
      rawPin: pin,
      isCheckIn: isCheckIn,
      method: 'center',
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF0F3D5E),
        foregroundColor: Colors.white,
        title: const Text('حضور أبو علي — جهاز المركز'),
        actions: [
          _SyncIconButton(controller: c),
          IconButton(
            tooltip: 'لوحة الإدارة',
            onPressed: () => openAdminIfAuthorized(context, c),
            icon: const Icon(Icons.admin_panel_settings),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(14),
        children: [
          Card(
            color: const Color(0xFF0F3D5E),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${arabicDayName()} — ${c.dateKey}',
                        style: const TextStyle(color: Colors.white70),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        'اضغط على اسمك لتسجيل الحضور أو الانصراف',
                        style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  Text(
                    nowTimeText(),
                    style: const TextStyle(
                      color: Colors.amber,
                      fontSize: 26,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (c.isLocating)
            const Padding(
              padding: EdgeInsets.all(8),
              child: LinearProgressIndicator(),
            ),
          const SizedBox(height: 10),
          for (final emp in c.employees) _buildEmployeeTile(emp, c),
        ],
      ),
    );
  }

  Widget _buildEmployeeTile(Employee emp, AttendanceController c) {
    final rec = c.todayRecordFor(emp.id);
    String badge = 'لم يحضر بعد';
    Color color = Colors.grey;
    IconData icon = Icons.login;

    if (rec != null) {
      if (rec.status == 'إجازة') {
        badge = 'إجازة اليوم';
        color = Colors.purple;
        icon = Icons.beach_access;
      } else if (rec.checkOutTime.isNotEmpty) {
        badge = 'انصرف (${rec.checkInTime} - ${rec.checkOutTime})';
        color = const Color(0xFF0F3D5E);
        icon = Icons.check_circle;
      } else if (rec.lateMinutes > 0) {
        badge = 'حاضر ${rec.checkInTime} • تأخير ${rec.lateMinutes} د';
        color = Colors.deepOrange;
        icon = Icons.logout;
      } else {
        badge = 'حاضر منذ ${rec.checkInTime}';
        color = Colors.green;
        icon = Icons.logout;
      }
    }

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        leading: CircleAvatar(
          backgroundColor: color,
          foregroundColor: Colors.white,
          child: Icon(icon),
        ),
        title: Text(
          emp.name,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
        ),
        subtitle: Text(
          '$badge\nالشيفت: ${emp.shiftStart} - ${emp.shiftEnd}',
        ),
        isThreeLine: true,
        trailing: const Icon(Icons.chevron_left),
        onTap: () => _onEmployeeTap(emp),
      ),
    );
  }
}

// ============================================================
// الوضع 2: شاشة تليفون الموظف الشخصي (GPS + جهاز مرتبط)
// ============================================================
class PersonalEmployeeScreen extends StatefulWidget {
  final AttendanceController controller;
  const PersonalEmployeeScreen({super.key, required this.controller});

  @override
  State<PersonalEmployeeScreen> createState() => _PersonalEmployeeScreenState();
}

class _PersonalEmployeeScreenState extends State<PersonalEmployeeScreen> {
  String _locationStatus = 'لم يتم فحص الموقع بعد';

  Future<void> _checkDistanceOnly() async {
    final c = widget.controller;
    if (!c.stationConfig.hasCoords) {
      setState(() {
        _locationStatus = 'لم يتم تثبيت موقع محطة أبو علي من الإدارة بعد.';
      });
      return;
    }
    setState(() => _locationStatus = 'جاري تحديد موقعك...');
    final loc = await DeviceBridge.getLocation();
    if (!mounted) return;
    if (!loc.ok) {
      setState(() => _locationStatus = loc.errorMessage);
      return;
    }
    if (loc.isMock) {
      setState(() => _locationStatus = 'تم رصد موقع وهمي (Fake GPS).');
      return;
    }
    final dist = haversineMeters(
      loc.lat,
      loc.lng,
      c.stationConfig.lat,
      c.stationConfig.lng,
    );
    final inside = dist <= c.stationConfig.allowedRadiusMeters;
    setState(() {
      _locationStatus = inside
          ? 'داخل نطاق المحطة (${dist.round()} م • دقة ${loc.accuracy.round()} م)'
          : 'خارج نطاق المحطة (${dist.round()} م — المسموح ${c.stationConfig.allowedRadiusMeters.round()} م)';
    });
  }

  Future<void> _doPunch(Employee emp, bool isCheckIn) async {
    final pin = await showPinDialog(
      context,
      title: isCheckIn ? 'تأكيد الحضور' : 'تأكيد الانصراف',
      subtitle: 'أدخل رمز PIN الخاص بك',
    );
    if (pin == null || !mounted) return;
    final msg = await widget.controller.punch(
      employee: emp,
      rawPin: pin,
      isCheckIn: isCheckIn,
      method: 'personal',
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final emp = c.findEmployee(c.boundEmployeeId);
    if (emp == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('حضور أبو علي')),
        body: Center(
          child: FilledButton(
            onPressed: () => openAdminIfAuthorized(context, c),
            child: const Text('الحساب غير موجود — دخول الإدارة'),
          ),
        ),
      );
    }

    final rec = c.todayRecordFor(emp.id);
    final canCheckIn =
        rec == null || (rec.checkInTime.isEmpty && rec.status != 'إجازة');
    final canCheckOut = rec != null &&
        rec.checkInTime.isNotEmpty &&
        rec.checkOutTime.isEmpty &&
        rec.status != 'إجازة';

    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF0F3D5E),
        foregroundColor: Colors.white,
        title: const Text('حضوري — محطة أبو علي'),
        actions: [
          _SyncIconButton(controller: c),
          IconButton(
            tooltip: 'لوحة الإدارة',
            onPressed: () => openAdminIfAuthorized(context, c),
            icon: const Icon(Icons.admin_panel_settings),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            color: const Color(0xFF0F3D5E),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    emp.name,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '${arabicDayName()} — ${c.dateKey}  |  الشيفت: ${emp.shiftStart} - ${emp.shiftEnd}',
                    style: const TextStyle(color: Colors.white70),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    rec == null
                        ? 'الحالة اليوم: لم يتم تسجيل الحضور بعد'
                        : rec.status == 'إجازة'
                            ? 'الحالة اليوم: إجازة'
                            : rec.checkOutTime.isNotEmpty
                                ? 'الحالة اليوم: اكتمل الشيفت (${rec.checkInTime} - ${rec.checkOutTime} • ${rec.workedHours.toStringAsFixed(2)} س)'
                                : 'الحالة اليوم: حاضر منذ ${rec.checkInTime}${rec.lateMinutes > 0 ? ' (تأخير ${rec.lateMinutes} د)' : ''}',
                    style: const TextStyle(
                      color: Colors.amber,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: ListTile(
              leading: const Icon(Icons.location_on, color: Color(0xFF0F3D5E)),
              title: const Text('فحص الموقع الجغرافي (GPS)'),
              subtitle: Text(_locationStatus),
              trailing: TextButton(
                onPressed: _checkDistanceOnly,
                child: const Text('فحص'),
              ),
            ),
          ),
          if (c.isLocating)
            const Padding(
              padding: EdgeInsets.all(8),
              child: LinearProgressIndicator(),
            ),
          const SizedBox(height: 18),
          FilledButton.icon(
            onPressed: (canCheckIn && !c.isLocating)
                ? () => _doPunch(emp, true)
                : null,
            icon: const Icon(Icons.login, size: 28),
            label: const Text(
              'تسجيل حضور الآن',
              style: TextStyle(fontSize: 18),
            ),
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF047857),
              padding: const EdgeInsets.symmetric(vertical: 18),
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: (canCheckOut && !c.isLocating)
                ? () => _doPunch(emp, false)
                : null,
            icon: const Icon(Icons.logout, size: 28),
            label: const Text(
              'تسجيل انصراف الآن',
              style: TextStyle(fontSize: 18),
            ),
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFB45309),
              padding: const EdgeInsets.symmetric(vertical: 18),
            ),
          ),
        ],
      ),
    );
  }
}

// ============================================================
// لوحة الإدارة (اليوم / الموظفون / الإعدادات والـ GPS)
// ============================================================
class AdminDashboardScreen extends StatefulWidget {
  final AttendanceController controller;
  final AdminAccount admin;
  const AdminDashboardScreen({
    super.key,
    required this.controller,
    required this.admin,
  });

  @override
  State<AdminDashboardScreen> createState() => _AdminDashboardScreenState();
}

class _AdminDashboardScreenState extends State<AdminDashboardScreen> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final tabs = <Widget>[
          _AdminTodayTab(
            controller: widget.controller,
            adminName: widget.admin.name,
          ),
          _AdminEmployeesTab(controller: widget.controller),
          _AdminSettingsTab(controller: widget.controller),
        ];

        return Scaffold(
          appBar: AppBar(
            backgroundColor: const Color(0xFF0F3D5E),
            foregroundColor: Colors.white,
            title: Text('الإدارة — ${widget.admin.name}'),
            actions: [_SyncIconButton(controller: widget.controller)],
          ),
          body: tabs[_tab],
          bottomNavigationBar: NavigationBar(
            selectedIndex: _tab,
            onDestinationSelected: (i) => setState(() => _tab = i),
            destinations: const [
              NavigationDestination(
                icon: Icon(Icons.today_outlined),
                selectedIcon: Icon(Icons.today),
                label: 'اليوم',
              ),
              NavigationDestination(
                icon: Icon(Icons.groups_outlined),
                selectedIcon: Icon(Icons.groups),
                label: 'الموظفون',
              ),
              NavigationDestination(
                icon: Icon(Icons.settings_outlined),
                selectedIcon: Icon(Icons.settings),
                label: 'الإعدادات',
              ),
            ],
          ),
        );
      },
    );
  }
}

class _AdminTodayTab extends StatelessWidget {
  final AttendanceController controller;
  final String adminName;
  const _AdminTodayTab({required this.controller, required this.adminName});

  @override
  Widget build(BuildContext context) {
    final c = controller;
    var present = 0;
    var late = 0;
    var leave = 0;
    var absent = 0;
    for (final e in c.employees) {
      final r = c.todayRecordFor(e.id);
      if (r == null) {
        absent++;
      } else if (r.status == 'إجازة') {
        leave++;
      } else if (r.lateMinutes > 0) {
        late++;
        present++;
      } else {
        present++;
      }
    }

    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        Card(
          color: const Color(0xFFE0F2FE),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _MiniStat(label: 'حضور', value: '$present'),
                _MiniStat(label: 'متأخر', value: '$late'),
                _MiniStat(label: 'إجازة', value: '$leave'),
                _MiniStat(label: 'لم يسجّل', value: '$absent'),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        FilledButton.icon(
          onPressed: () async {
            final text = c.buildAttendanceReport();
            await Clipboard.setData(ClipboardData(text: text));
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('تم نسخ تقرير الحضور — الصقه على واتساب'),
              ),
            );
          },
          icon: const Icon(Icons.copy),
          label: const Text('نسخ تقرير الحضور اليومي للواتساب'),
        ),
        const SizedBox(height: 10),
        for (final emp in c.employees) _buildAdminRow(context, emp),
      ],
    );
  }

  Widget _buildAdminRow(BuildContext context, Employee emp) {
    final rec = controller.todayRecordFor(emp.id);
    final statusText = rec == null
        ? 'لم يسجّل بعد'
        : rec.status == 'إجازة'
            ? 'إجازة'
            : rec.checkOutTime.isNotEmpty
                ? 'حضور ${rec.checkInTime} | انصراف ${rec.checkOutTime} (${rec.workedHours.toStringAsFixed(1)} س)'
                : 'حاضر منذ ${rec.checkInTime}${rec.lateMinutes > 0 ? ' (تأخير ${rec.lateMinutes} د)' : ''}';
    final methodLabel = rec == null
        ? ''
        : rec.method == 'personal'
            ? ' • GPS'
            : rec.method == 'center'
                ? ' • المركز'
                : ' • يدوي';

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        title: Text(
          emp.name,
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        subtitle: Text('$statusText$methodLabel'),
        trailing: Wrap(
          spacing: 2,
          children: [
            IconButton(
              tooltip: 'إجازة / إلغاء إجازة',
              onPressed: () => controller.adminSetLeave(emp, adminName),
              icon: Icon(
                Icons.beach_access,
                color: rec?.status == 'إجازة' ? Colors.purple : Colors.grey,
              ),
            ),
            IconButton(
              tooltip: 'تعديل يدوي',
              onPressed: () async {
                final res = await showDialog>(
                  context: context,
                  builder: (_) => _ManualEditDialog(
                    employeeName: emp.name,
                    initialIn: rec?.checkInTime ?? '',
                    initialOut: rec?.checkOutTime ?? '',
                  ),
                );
                if (res == null) return;
                await controller.adminManualSave(
                  emp: emp,
                  checkInTime: res['in'] ?? '',
                  checkOutTime: res['out'] ?? '',
                  adminName: adminName,
                );
              },
              icon: const Icon(Icons.edit),
            ),
          ],
        ),
      ),
    );
  }
}

class _ManualEditDialog extends StatefulWidget {
  final String employeeName;
  final String initialIn;
  final String initialOut;
  const _ManualEditDialog({
    required this.employeeName,
    required this.initialIn,
    required this.initialOut,
  });

  @override
  State<_ManualEditDialog> createState() => _ManualEditDialogState();
}

class _ManualEditDialogState extends State<_ManualEditDialog> {
  late final TextEditingController _inCtrl;
  late final TextEditingController _outCtrl;

  @override
  void initState() {
    super.initState();
    _inCtrl = TextEditingController(text: widget.initialIn);
    _outCtrl = TextEditingController(text: widget.initialOut);
  }

  @override
  void dispose() {
    _inCtrl.dispose();
    _outCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('تعديل يدوي: ${widget.employeeName}'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _inCtrl,
            textDirection: TextDirection.ltr,
            decoration: const InputDecoration(
              labelText: 'وقت الحضور (مثال 09:05)',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _outCtrl,
            textDirection: TextDirection.ltr,
            decoration: const InputDecoration(
              labelText: 'وقت الانصراف (مثال 18:00)',
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('إلغاء'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop({
            'in': _inCtrl.text.trim(),
            'out': _outCtrl.text.trim(),
          }),
          child: const Text('حفظ'),
        ),
      ],
    );
  }
}

class _AdminEmployeesTab extends StatelessWidget {
  final AttendanceController controller;
  const _AdminEmployeesTab({required this.controller});

  Future<void> _openEditor(BuildContext context, {Employee? existing}) async {
    final saved = await showDialog<Employee>(
      context: context,
      builder: (_) => _EmployeeEditorDialog(existing: existing),
    );
    if (saved == null) return;
    await controller.saveEmployee(saved);
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        FilledButton.icon(
          onPressed: () => _openEditor(context),
          icon: const Icon(Icons.person_add),
          label: const Text('إضافة موظف جديد'),
        ),
        const SizedBox(height: 12),
        for (final emp in controller.employees)
          Card(
            margin: const EdgeInsets.only(bottom: 8),
            child: ListTile(
              title: Text(
                emp.name,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              subtitle: Text(
                'PIN: ${emp.pin} • الشيفت: ${emp.shiftStart}-${emp.shiftEnd} (سماح ${emp.graceMinutes} د)\n'
                '${emp.boundDeviceId.isEmpty ? 'الجهاز: غير مرتبط بعد' : 'الجهاز: مرتبط (${emp.boundDeviceId.length > 6 ? emp.boundDeviceId.substring(0, 6) : emp.boundDeviceId}...)'}',
              ),
              isThreeLine: true,
              trailing: Wrap(
                spacing: 2,
                children: [
                  if (emp.boundDeviceId.isNotEmpty)
                    IconButton(
                      tooltip: 'فك ربط الجهاز',
                      onPressed: () async {
                        await controller.unbindEmployeeDevice(emp);
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('تم فك ربط جهاز ${emp.name}')),
                        );
                      },
                      icon: const Icon(Icons.link_off, color: Colors.orange),
                    ),
                  IconButton(
                    tooltip: 'تعديل البيانات',
                    onPressed: () => _openEditor(context, existing: emp),
                    icon: const Icon(Icons.edit),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _EmployeeEditorDialog extends StatefulWidget {
  final Employee? existing;
  const _EmployeeEditorDialog({this.existing});

  @override
  State<_EmployeeEditorDialog> createState() => _EmployeeEditorDialogState();
}

class _EmployeeEditorDialogState extends State<_EmployeeEditorDialog> {
  late final TextEditingController _nameCtrl;
  late final TextEditingController _pinCtrl;
  late final TextEditingController _startCtrl;
  late final TextEditingController _endCtrl;
  late final TextEditingController _graceCtrl;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _nameCtrl = TextEditingController(text: e?.name ?? '');
    _pinCtrl = TextEditingController(text: e?.pin ?? '1234');
    _startCtrl = TextEditingController(text: e?.shiftStart ?? '09:00');
    _endCtrl = TextEditingController(text: e?.shiftEnd ?? '18:00');
    _graceCtrl = TextEditingController(text: '${e?.graceMinutes ?? 15}');
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _pinCtrl.dispose();
    _startCtrl.dispose();
    _endCtrl.dispose();
    _graceCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.existing == null ? 'إضافة موظف' : 'تعديل بيانات الموظف'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(
                labelText: 'اسم الموظف',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _pinCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'كود PIN (4–6 أرقام)',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _startCtrl,
                    textDirection: TextDirection.ltr,
                    decoration: const InputDecoration(
                      labelText: 'بداية (09:00)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _endCtrl,
                    textDirection: TextDirection.ltr,
                    decoration: const InputDecoration(
                      labelText: 'نهاية (18:00)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _graceCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'فترة السماح (دقائق)',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('إلغاء'),
        ),
        FilledButton(
          onPressed: () {
            final name = _nameCtrl.text.trim();
            final pin = normalizeDigits(_pinCtrl.text);
            if (name.isEmpty || pin.length < 4) return;
            final e = Employee(
              id: widget.existing?.id ?? makeId('emp'),
              name: name,
              pin: pin,
              shiftStart: normalizeDigits(_startCtrl.text).isEmpty
                  ? '09:00'
                  : normalizeDigits(_startCtrl.text),
              shiftEnd: normalizeDigits(_endCtrl.text).isEmpty
                  ? '18:00'
                  : normalizeDigits(_endCtrl.text),
              graceMinutes: parseNum(_graceCtrl.text).round(),
              boundDeviceId: widget.existing?.boundDeviceId ?? '',
            );
            Navigator.of(context).pop(e);
          },
          child: const Text('حفظ'),
        ),
      ],
    );
  }
}

class _AdminSettingsTab extends StatefulWidget {
  final AttendanceController controller;
  const _AdminSettingsTab({required this.controller});

  @override
  State<_AdminSettingsTab> createState() => _AdminSettingsTabState();
}

class _AdminSettingsTabState extends State<_AdminSettingsTab> {
  late final TextEditingController _urlCtrl;
  late final TextEditingController _tokenCtrl;
  late final TextEditingController _latCtrl;
  late final TextEditingController _lngCtrl;
  late final TextEditingController _radiusCtrl;
  late bool _requireGpsCenter;

  @override
  void initState() {
    super.initState();
    final c = widget.controller;
    _urlCtrl = TextEditingController(text: c.scriptUrl);
    _tokenCtrl = TextEditingController(text: c.apiToken);
    _latCtrl = TextEditingController(
      text: c.stationConfig.lat != 0 ? c.stationConfig.lat.toString() : '',
    );
    _lngCtrl = TextEditingController(
      text: c.stationConfig.lng != 0 ? c.stationConfig.lng.toString() : '',
    );
    _radiusCtrl = TextEditingController(
      text: c.stationConfig.allowedRadiusMeters.round().toString(),
    );
    _requireGpsCenter = c.stationConfig.requireGpsOnCenter;
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _tokenCtrl.dispose();
    _latCtrl.dispose();
    _lngCtrl.dispose();
    _radiusCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'ربط Google Sheets (Apps Script)',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _urlCtrl,
                  textDirection: TextDirection.ltr,
                  decoration: const InputDecoration(
                    labelText: 'رابط Web App URL',
                    border: OutlineInputBorder(),
                  ),
                  maxLines: 2,
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _tokenCtrl,
                  textDirection: TextDirection.ltr,
                  decoration: const InputDecoration(
                    labelText: 'API Token',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                FilledButton(
                  onPressed: () async {
                    await c.saveConnection(_urlCtrl.text, _tokenCtrl.text);
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('تم حفظ بيانات الربط')),
                    );
                  },
                  child: const Text('حفظ رابط الشيت'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'إحداثيات محطة أبو علي (نطاق الـ GPS)',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                FilledButton.tonalIcon(
                  onPressed: c.isLocating
                      ? null
                      : () async {
                          final msg = await c.captureStationLocation();
                          if (!context.mounted) return;
                          _latCtrl.text = c.stationConfig.lat != 0
                              ? c.stationConfig.lat.toString()
                              : '';
                          _lngCtrl.text = c.stationConfig.lng != 0
                              ? c.stationConfig.lng.toString()
                              : '';
                          ScaffoldMessenger.of(context)
                              .showSnackBar(SnackBar(content: Text(msg)));
                        },
                  icon: const Icon(Icons.my_location),
                  label: const Text('تثبيت موقع المحطة الحالي تلقائياً'),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _latCtrl,
                        textDirection: TextDirection.ltr,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                          signed: true,
                        ),
                        decoration: const InputDecoration(
                          labelText: 'خط العرض (Lat)',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: _lngCtrl,
                        textDirection: TextDirection.ltr,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                          signed: true,
                        ),
                        decoration: const InputDecoration(
                          labelText: 'خط الطول (Lng)',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _radiusCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'نصف القطر المسموح بالمتر (مثلاً 100)',
                    border: OutlineInputBorder(),
                  ),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('طلب GPS أيضاً على تليفون المركز'),
                  value: _requireGpsCenter,
                  onChanged: (v) => setState(() => _requireGpsCenter = v),
                ),
                FilledButton(
                  onPressed: () async {
                    final radius = parseNum(_radiusCtrl.text);
                    final cfg = c.stationConfig.copyWith(
                      lat: parseNum(_latCtrl.text),
                      lng: parseNum(_lngCtrl.text),
                      allowedRadiusMeters: radius > 0 ? radius : 100,
                      requireGpsOnCenter: _requireGpsCenter,
                    );
                    await c.saveStationConfig(cfg);
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('تم حفظ إعدادات الـ GPS')),
                    );
                  },
                  child: const Text('حفظ إعدادات الموقع'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Card(
          child: ListTile(
            leading: const Icon(Icons.swap_horiz, color: Colors.deepOrange),
            title: const Text('تغيير وضع هذا التليفون'),
            subtitle: Text(
              c.deviceMode == 'center'
                  ? 'الوضع الحالي: تليفون المركز'
                  : c.deviceMode == 'personal'
                      ? 'الوضع الحالي: تليفون موظف شخصي'
                      : 'غير محدد',
            ),
            onTap: () async {
              await c.resetDeviceMode();
              if (!context.mounted) return;
              Navigator.of(context).popUntil((route) => route.isFirst);
            },
          ),
        ),
      ],
    );
  }
}

class _MiniStat extends StatelessWidget {
  final String label;
  final String value;
  const _MiniStat({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text(
          value,
          style: const TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.bold,
            color: Color(0xFF0F3D5E),
          ),
        ),
        Text(label, style: const TextStyle(fontSize: 12)),
      ],
    );
  }
}

class _SyncIconButton extends StatelessWidget {
  final AttendanceController controller;
  const _SyncIconButton({required this.controller});

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: 'مزامنة',
      onPressed: controller.isSyncing
          ? null
          : () async {
              final msg = await controller.syncNow();
              if (!context.mounted) return;
              ScaffoldMessenger.of(context)
                  .showSnackBar(SnackBar(content: Text(msg)));
            },
      icon: Stack(
        clipBehavior: Clip.none,
        children: [
          controller.isSyncing
              ? const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : const Icon(Icons.sync),
          if (controller.pendingCount > 0 && !controller.isSyncing)
            Positioned(
              right: -6,
              top: -6,
              child: Container(
                padding: const EdgeInsets.all(3),
                decoration: const BoxDecoration(
                  color: Colors.amber,
                  shape: BoxShape.circle,
                ),
                child: Text(
                  '${controller.pendingCount}',
                  style: const TextStyle(
                    fontSize: 10,
                    color: Colors.black,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
