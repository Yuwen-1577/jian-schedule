import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/course.dart';
import '../models/schedule_set.dart';
import '../models/time_slot.dart';
import '../models/workspace/semester.dart';
import '../services/database_service.dart';
import '../services/demo_workspace_seeder.dart';
import '../services/notification_service.dart';
import '../services/schedule_data_validator.dart';
import '../services/wakeup_bin_parser.dart';
import '../services/widget_service.dart';
import '../utils/constants.dart';

class ScheduleProvider extends ChangeNotifier {
  ScheduleProvider({DatabaseService? db}) : _db = db ?? DatabaseService();

  final DatabaseService _db;
  SharedPreferences? _prefs;

  List<Course> _courses = [];
  List<TimeSlot> _timeSlots = List.from(defaultTimeSlots);
  int _viewedWeek = 1;
  DateTime _selectedDate = _dateOnly(DateTime.now());
  int _maxPeriod = 12;
  DateTime _semesterStart = defaultSemesterStart;

  List<ScheduleSet> _scheduleSets = [];
  String _activeSetId = defaultSetId;
  bool _initialized = false;
  bool _disposed = false;
  String? _loadError;
  int _dataRevision = 0;
  int _syncRevision = 0;
  int _loadGeneration = 0;
  Future<void>? _backgroundSyncQueue;

  // Getters
  List<Course> get courses => List.unmodifiable(_courses);
  List<TimeSlot> get timeSlots => List.unmodifiable(_timeSlots);
  int get viewedWeek => _viewedWeek;
  int? get actualTeachingWeek =>
      calculateCurrentTeachingWeek(_semesterStart, maxWeeks: maxWeeks);
  DateTime get selectedDate => _selectedDate;
  int get maxPeriod => _maxPeriod;
  int get maxWeeks => activeSet?.maxWeeks ?? maxWeekCount;
  DateTime get semesterStart => _semesterStart;
  List<ScheduleSet> get scheduleSets => List.unmodifiable(_scheduleSets);
  String get activeSetId => _activeSetId;
  bool get initialized => _initialized;
  String? get loadError => _loadError;
  int get dataRevision => _dataRevision;

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  ScheduleSet? get activeSet {
    if (_scheduleSets.isEmpty) return null;
    return _scheduleSets.firstWhere(
      (s) => s.id == _activeSetId,
      orElse: () => _scheduleSets.first,
    );
  }

  // 获取指定周几的课程 (已按节次排序)
  List<Course> getCoursesForDay(int week, int day) {
    return _courses
        .where((c) => c.day == day && c.isActiveInWeek(week))
        .toList()
      ..sort((a, b) => a.startPeriod.compareTo(b.startPeriod));
  }

  // 获取今日课程
  List<Course> getTodayCourses() {
    final teachingWeek = actualTeachingWeek;
    if (teachingWeek == null) return const [];
    final today = DateTime.now().weekday; // 1=Mon
    return getCoursesForDay(teachingWeek, today);
  }

  // 根据真实日期重置浏览周；假期时仍停留在最近的可浏览边界周。
  void recalculateWeek() {
    _viewedWeek = calculateCurrentWeek(_semesterStart, maxWeeks: maxWeeks);
    _selectedDate = _dateOnly(DateTime.now());
    _safeNotify();
  }

  /// 获取指定 DateTime 对应的课程列表
  /// 自动计算该日期对应的教学周和星期几
  List<Course> getCoursesForDate(DateTime date) {
    final week = calculateTeachingWeekForDate(date);
    if (week == null) return const [];
    final day = date.weekday; // 1=Mon
    return getCoursesForDay(week, day);
  }

  /// 计算指定日期对应的可浏览周，结果始终限制在 1..maxWeeks（DATA-12）。
  int calculateWeekForDate(DateTime date) {
    return calculateTeachingWeek(_semesterStart, date, maxWeeks: maxWeeks);
  }

  /// 计算指定日期对应的真实教学周，日期在学期外时返回 null（DATA-12）。
  int? calculateTeachingWeekForDate(DateTime date) {
    return calculateTeachingWeekOrNull(
      _semesterStart,
      date,
      maxWeeks: maxWeeks,
    );
  }

  // 切换周次
  void setWeek(int week) {
    _viewedWeek = week.clamp(1, maxWeeks);
    _safeNotify();
  }

  void setSelectedDate(DateTime date) {
    final normalized = _dateOnly(date);
    if (normalized == _selectedDate) return;
    _selectedDate = normalized;
    _safeNotify();
  }

  // 设置学期开始日期
  Future<void> setSemesterStart(DateTime date) async {
    final normalized = normalizeSemesterStart(date);
    _semesterStart = normalized;
    final set = activeSet;
    if (set != null) {
      set.semesterStart = normalized;
      await _db.updateScheduleSet(set);
      if (_disposed) return;
    }
    // DATA-14：先递增 _dataRevision（在 _syncAll 内）再通知监听者，避免 WorkspaceProvider 漏刷
    _syncAll();
    recalculateWeek();
  }

  /// 应用回到前台或跨天/跨时区时调用：若日期已跨越自然日，自动校准当前教学周，并重新对齐小部件与提醒排程。
  void refreshOnResume({bool rescheduleNotifications = true}) {
    if (_disposed || !_initialized) return;
    final today = _dateOnly(DateTime.now());
    final dayChanged = today != _selectedDate;
    if (dayChanged) {
      _selectedDate = today;
      _viewedWeek = calculateCurrentWeek(_semesterStart, maxWeeks: maxWeeks);
      _safeNotify();
    }
    if (dayChanged || rescheduleNotifications) {
      _syncAll();
    }
  }

  // 加载数据（带世代保护 + 失败降级重试，防止并发切换学期/刷新时旧结果回写或启动死锁，修复 P1-14/P2-4.4）
  Future<void> loadData() async {
    final gen = ++_loadGeneration;
    _loadError = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_disposed || gen != _loadGeneration) return;
      _prefs = prefs;

      final fetchedSets = await _db.getScheduleSets();
      if (_disposed || gen != _loadGeneration) return;

      // 从 SharedPreferences 恢复上次活跃的课表集 ID
      var nextActiveSetId = _activeSetId;
      final savedId = prefs.getString('activeSetId');
      if (savedId != null && fetchedSets.any((s) => s.id == savedId)) {
        nextActiveSetId = savedId;
      } else if (fetchedSets.isNotEmpty &&
          !fetchedSets.any((s) => s.id == nextActiveSetId)) {
        nextActiveSetId = fetchedSets.first.id;
      }

      // 计算目标学期开始日期
      DateTime nextSemesterStart = _semesterStart;
      final targetSet = fetchedSets.isEmpty
          ? null
          : fetchedSets.firstWhere(
              (s) => s.id == nextActiveSetId,
              orElse: () => fetchedSets.first,
            );
      if (targetSet != null) {
        final normalized = normalizeSemesterStart(targetSet.semesterStart);
        nextSemesterStart = normalized;
        if (normalized != targetSet.semesterStart) {
          targetSet.semesterStart = normalized;
          await _db.updateScheduleSet(targetSet);
          if (_disposed || gen != _loadGeneration) return;
        }
      }

      final fetchedCourses = await _db.getCoursesBySet(nextActiveSetId);
      if (_disposed || gen != _loadGeneration) return;
      final fetchedTimeSlots = await _db.getTimeSlots(
        semesterId: nextActiveSetId,
      );
      if (_disposed || gen != _loadGeneration) return;

      if (fetchedSets.isNotEmpty && savedId != nextActiveSetId) {
        await prefs.setString('activeSetId', nextActiveSetId);
        if (_disposed || gen != _loadGeneration) return;
      }

      _scheduleSets = fetchedSets;
      _activeSetId = nextActiveSetId;
      _semesterStart = nextSemesterStart;
      _courses = fetchedCourses;
      _timeSlots = fetchedTimeSlots;
      _maxPeriod = fetchedTimeSlots.isNotEmpty
          ? fetchedTimeSlots.last.period
          : 12;
      _viewedWeek = calculateCurrentWeek(_semesterStart, maxWeeks: maxWeeks);
      _selectedDate = _dateOnly(DateTime.now());
      _initialized = true;
      _loadError = null;
      _syncAll();
      _safeNotify();
    } catch (e, st) {
      debugPrint('ScheduleProvider.loadData failed: $e\n$st');
      if (_disposed || gen != _loadGeneration) return;
      _loadError = '本地数据库加载失败：$e';
      _safeNotify();
    }
  }

  Future<void> _loadCoursesForActiveSet() async {
    final targetSetId = _activeSetId;
    final loaded = await _db.getCoursesBySet(targetSetId);
    if (_disposed || _activeSetId != targetSetId) return;
    _courses = loaded;
  }

  // 切换课表集（捕获不可变目标学期 ID + 世代令牌，所有查询完成后一次性原子提交，修复 P1-14）
  Future<void> switchSet(String setId) async {
    if (setId == _activeSetId) return;
    if (!_scheduleSets.any((set) => set.id == setId)) return;

    final targetSetId = setId;
    final gen = ++_loadGeneration;
    final targetSet = _scheduleSets.firstWhere((s) => s.id == targetSetId);

    final normalized = normalizeSemesterStart(targetSet.semesterStart);
    if (normalized != targetSet.semesterStart) {
      targetSet.semesterStart = normalized;
      await _db.updateScheduleSet(targetSet);
      if (_disposed || gen != _loadGeneration) return;
    }

    final fetchedCourses = await _db.getCoursesBySet(targetSetId);
    if (_disposed || gen != _loadGeneration) return;
    final fetchedTimeSlots = await _db.getTimeSlots(semesterId: targetSetId);
    if (_disposed || gen != _loadGeneration) return;

    // 持久化当前活跃集 ID，供小部件背景回调读取
    await _prefs?.setString('activeSetId', targetSetId);
    if (_disposed || gen != _loadGeneration) return;

    _activeSetId = targetSetId;
    _semesterStart = normalized;
    _courses = fetchedCourses;
    _timeSlots = fetchedTimeSlots;
    _maxPeriod = fetchedTimeSlots.isNotEmpty ? fetchedTimeSlots.last.period : 12;
    _viewedWeek = calculateCurrentWeek(_semesterStart, maxWeeks: maxWeeks);
    _selectedDate = _dateOnly(DateTime.now());
    _syncAll();
    _safeNotify();
  }

  // 创建课表集
  Future<ScheduleSet> createSet(
    String name, {
    DateTime? semesterStart,
    int maxWeeks = maxWeekCount,
  }) async {
    final maxOrder = _scheduleSets.isEmpty
        ? 0
        : _scheduleSets.map((s) => s.sortOrder).reduce((a, b) => a > b ? a : b);
    final set = ScheduleSet(
      name: name,
      semesterStart: normalizeSemesterStart(
        semesterStart ?? defaultSemesterStart,
      ),
      sortOrder: maxOrder + 1,
      maxWeeks: maxWeeks.clamp(1, maxAllowedSemesterWeeks).toInt(),
    );
    await _db.insertScheduleSet(set);
    if (_disposed) return set;
    _scheduleSets.add(set);
    _safeNotify();
    return set;
  }

  /// 更新指定学期的元信息（名称/开学日/总周数）并同步持久化。
  Future<void> updateScheduleSetMeta(ScheduleSet updated) async {
    final idx = _scheduleSets.indexWhere((s) => s.id == updated.id);
    if (idx == -1) return;
    final normalized = updated.copyWith(
      semesterStart: normalizeSemesterStart(updated.semesterStart),
      maxWeeks: updated.maxWeeks.clamp(1, maxAllowedSemesterWeeks).toInt(),
    );
    await _db.updateScheduleSet(normalized);
    if (_disposed) return;
    _scheduleSets[idx] = normalized;
    if (_activeSetId == normalized.id) {
      _semesterStart = normalized.semesterStart;
      if (_viewedWeek > normalized.maxWeeks) {
        _viewedWeek = normalized.maxWeeks;
      }
      _syncAll();
    }
    _safeNotify();
  }

  /// 更新当前活跃学期的总教学周数（范围 1..maxAllowedSemesterWeeks）并持久化到 SQLite。
  Future<void> setMaxWeeks(int weeks) async {
    final clamped = weeks.clamp(1, maxAllowedSemesterWeeks).toInt();
    final idx = _scheduleSets.indexWhere((s) => s.id == _activeSetId);
    if (idx == -1) return;
    final current = _scheduleSets[idx];
    if (current.maxWeeks == clamped) return;
    final updated = current.copyWith(maxWeeks: clamped);
    await _db.updateScheduleSet(updated);
    if (_disposed) return;
    _scheduleSets[idx] = updated;
    if (_viewedWeek > clamped) {
      _viewedWeek = clamped;
    }
    _syncAll();
    _safeNotify();
  }

  // 重命名课表集
  Future<void> renameSet(String id, String name) async {
    final set = _scheduleSets.firstWhere((s) => s.id == id);
    set.name = name;
    await _db.updateScheduleSet(set);
    if (_disposed) return;
    _safeNotify();
  }

  // 删除课表集
  Future<void> deleteSet(String id) async {
    if (_scheduleSets.length <= 1) return; // 不能删除最后一个
    await _db.deleteScheduleSet(id);
    if (_disposed) return;
    _scheduleSets.removeWhere((s) => s.id == id);
    // 如果删除的是当前活动集，切换到第一个（switchSet 内部已通知）
    if (_activeSetId == id && _scheduleSets.isNotEmpty) {
      await switchSet(_scheduleSets.first.id);
    } else {
      _safeNotify();
    }
  }

  // 添加课程（写库后按当前学期回读权威联表行，确保新建排课的 subjectId 与同科属性立即可见）
  Future<void> addCourse(Course course) async {
    await addCourses([course]);
  }

  /// 批量添加多节排课（同科多时段新建或离线表格导入），单事务写入并直接同步解析后的权威 subjectId，免去多余联表二次查询。
  Future<void> addCourses(List<Course> courses) async {
    if (courses.isEmpty) return;
    final targetSetId = _activeSetId;
    for (final course in courses) {
      course.scheduleSetId = targetSetId;
    }
    final inserted = await _db.insertCourses(courses);
    if (_disposed || _activeSetId != targetSetId) return;
    for (final c in inserted) {
      final idx = _courses.indexWhere((existing) => existing.id == c.id);
      if (idx >= 0) {
        _courses[idx] = c;
      } else {
        _courses.add(c);
      }
    }
    _syncAll();
    _safeNotify();
  }

  // 更新课程（写库后回读权威联表行，保证多时段同科目的教师/颜色/备注与重命名同步刷新）
  Future<void> updateCourse(
    Course course, {
    bool renameWholeSubject = false,
  }) async {
    final targetSetId = course.scheduleSetId.isNotEmpty
        ? course.scheduleSetId
        : _activeSetId;
    await _db.updateCourse(course, renameWholeSubject: renameWholeSubject);
    if (_disposed || _activeSetId != targetSetId) return;
    _courses = await _db.getCoursesBySet(targetSetId);
    if (_disposed || _activeSetId != targetSetId) return;
    _syncAll();
    _safeNotify();
  }

  // 清空当前课表集所有课程
  Future<void> clearAllCourses() async {
    final targetSetId = _activeSetId;
    await _db.deleteCoursesBySet(targetSetId);
    if (_disposed || _activeSetId != targetSetId) return;
    _courses.clear();
    _syncAll();
    _safeNotify();
  }

  // 删除课程
  Future<void> deleteCourse(String id) async {
    final targetSetId = _activeSetId;
    await _db.deleteCourse(id);
    if (_disposed || _activeSetId != targetSetId) return;
    _courses.removeWhere((c) => c.id == id);
    _syncAll();
    _safeNotify();
  }

  // 更新时间段
  Future<void> updateTimeSlot(TimeSlot slot) async {
    final targetSetId = _activeSetId;
    await _db.updateTimeSlot(slot, semesterId: targetSetId);
    if (_disposed || _activeSetId != targetSetId) return;
    final index = _timeSlots.indexWhere((t) => t.period == slot.period);
    if (index != -1) {
      _timeSlots[index] = slot;
    } else {
      _timeSlots.add(slot);
    }
    _timeSlots.sort((a, b) => a.period.compareTo(b.period));
    _maxPeriod = _timeSlots.isNotEmpty ? _timeSlots.last.period : 12;
    _syncAll();
    _safeNotify();
  }

  // 保存所有时间段（保存前校验所属学期全部课程结束节次不越界，修复 P1-15）
  Future<void> saveTimeSlots(
    List<TimeSlot> slots, {
    String? semesterId,
  }) async {
    final targetSetId = semesterId ?? _activeSetId;
    final normalized =
        slots
            .map(
              (slot) => TimeSlot(
                period: slot.period,
                startTime: slot.startTime,
                endTime: slot.endTime,
              ),
            )
            .toList()
          ..sort((a, b) => a.period.compareTo(b.period));

    final targetCourses = await _db.getCoursesBySet(targetSetId);
    ScheduleDataValidator.ensureCoursesFitTimeSlots(targetCourses, normalized);

    await _db.saveTimeSlots(normalized, semesterId: targetSetId);
    if (_disposed || _activeSetId != targetSetId) return;
    _timeSlots = normalized;
    _maxPeriod = normalized.isEmpty
        ? 12
        : normalized.map((slot) => slot.period).reduce((a, b) => a > b ? a : b);
    _syncAll();
    _safeNotify();
  }

  // 导出 JSON
  Future<String> exportJson() =>
      _db.exportToJson(activeSemesterId: _activeSetId);

  // 导入 JSON（v3.0 全量工作台或 v1.0/v2.0 历史备份）
  Future<Map<String, dynamic>> importJson(String jsonStr) async {
    final result = await _db.importFromJson(jsonStr);
    if (_disposed) return result;
    final activeSemId = result['activeSemesterId'] as String?;
    if (activeSemId != null && activeSemId.isNotEmpty) {
      _prefs ??= await SharedPreferences.getInstance();
      if (_disposed) return result;
      await _prefs?.setString('activeSetId', activeSemId);
      _activeSetId = activeSemId;
    }
    await loadData();
    return result;
  }

  /// 手动立即创建一份本地安全恢复点快照（JSON v3.0）。
  Future<String?> createLocalRestorePoint({
    Future<String> Function()? restorePointDirResolver,
  }) => _db.createAutoRestorePoint(
    restorePointDirResolver: restorePointDirResolver,
  );

  /// 查询全部本地安全恢复点列表（按时间倒序）。
  Future<List<LocalRestorePointInfo>> listLocalRestorePoints({
    Future<String> Function()? restorePointDirResolver,
  }) => _db.listLocalRestorePoints(
    restorePointDirResolver: restorePointDirResolver,
  );

  /// 从指定本地安全恢复点一键回滚，并自动刷新当前激活学期与课表状态。
  Future<Map<String, dynamic>> restoreFromLocalRestorePoint(
    String filePath, {
    Future<String> Function()? restorePointDirResolver,
  }) async {
    final result = await _db.restoreFromLocalRestorePoint(
      filePath,
      restorePointDirResolver: restorePointDirResolver,
    );
    if (_disposed) return result;
    final activeSemId = result['activeSemesterId'] as String?;
    if (activeSemId != null && activeSemId.isNotEmpty) {
      _prefs ??= await SharedPreferences.getInstance();
      if (_disposed) return result;
      await _prefs?.setString('activeSetId', activeSemId);
      _activeSetId = activeSemId;
    }
    await loadData();
    return result;
  }

  /// 删除指定本地安全恢复点。
  Future<bool> deleteLocalRestorePoint(
    String filePath, {
    Future<String> Function()? restorePointDirResolver,
  }) => _db.deleteLocalRestorePoint(
    filePath,
    restorePointDirResolver: restorePointDirResolver,
  );

  // 原生导入 WakeUp .bin：以独立新学期写入并自动切换，不覆盖其他学期
  Future<Semester> importWakeupBin(WakeupBinImportResult result) async {
    final semester = await _db.importWakeupResult(result);
    if (_disposed) return semester;
    _scheduleSets = await _db.getScheduleSets();
    if (_disposed) return semester;
    await switchSet(semester.id);
    return semester;
  }

  /// 清空现有数据并载入一套完整 2026 秋季学期演示工作台数据（含课表、DDL/考试、Markdown 笔记与多题型题库）。
  ///
  /// 若本地已有真实用户数据，重置前会自动生成一份本地安全恢复点快照（JSON v3.0），
  /// 返回恢复点文件路径（无既有用户数据时返回 null）。
  Future<String?> resetToDemoWorkspace({
    Future<String> Function()? restorePointDirResolver,
  }) async {
    String? restorePointPath;
    if (await _db.hasUserWorkspaceData()) {
      restorePointPath = await _db.createAutoRestorePoint(
        restorePointDirResolver: restorePointDirResolver,
      );
    }
    if (_disposed) return restorePointPath;
    final targetId = await DemoWorkspaceSeeder.resetAndSeedShowcase(_db);
    if (_disposed) return restorePointPath;
    _prefs ??= await SharedPreferences.getInstance();
    if (_disposed) return restorePointPath;
    await _prefs?.setString('activeSetId', targetId);
    _activeSetId = targetId;
    await loadData();
    if (_disposed) return restorePointPath;
    _selectedDate = _dateOnly(DateTime.now());
    _viewedWeek = calculateCurrentWeek(_semesterStart, maxWeeks: maxWeeks);
    _syncAll();
    _safeNotify();
    return restorePointPath;
  }

  // 导入课程到当前课表集
  Future<int> importCoursesToActiveSet(List<Course> courses) async {
    final fingerprints = _courses.map(_courseFingerprint).toSet();
    final coursesToInsert = <Course>[];
    for (final course in courses) {
      course.scheduleSetId = _activeSetId;
      if (fingerprints.add(_courseFingerprint(course))) {
        coursesToInsert.add(course);
      }
    }
    if (coursesToInsert.isEmpty) return 0;

    await _db.insertCourses(coursesToInsert);
    if (_disposed) return coursesToInsert.length;
    await _loadCoursesForActiveSet();
    if (_disposed) return coursesToInsert.length;
    // DATA-14：先递增 _dataRevision 再 notifyListeners，保证 WorkspaceProvider 感知更新
    _syncAll();
    _safeNotify();
    return coursesToInsert.length;
  }

  String _courseFingerprint(Course course) {
    final weeks = List<int>.from(course.activeWeeks)..sort();
    return [
      course.name.trim(),
      course.teacher.trim(),
      course.room.trim(),
      course.day,
      course.startPeriod,
      course.duration,
      weeks.join(','),
    ].join('|');
  }

  // 同步桌面小部件数据
  Future<void> _syncWidgetData() async {
    if (kIsWeb || !(Platform.isAndroid || Platform.isIOS)) return;
    try {
      // 同步学期开始日期（小部件用于计算当前教学周）
      await WidgetService.syncSemesterStart(_semesterStart);

      // 获取今日课程
      final teachingWeek = calculateCurrentTeachingWeek(
        _semesterStart,
        maxWeeks: maxWeeks,
      );
      final todayCourses = teachingWeek == null
          ? const <Course>[]
          : getCoursesForDay(teachingWeek, DateTime.now().weekday);
      await WidgetService.syncAllCourses(_courses, _timeSlots);
      await WidgetService.syncTodayCourses(todayCourses, _timeSlots);

      // 同步周课表网格
      await WidgetService.syncWeekGrid(_courses, teachingWeek);

      // 更新所有小部件
      await WidgetService.updateAll();
    } catch (e) {
      // Widget同步失败不影响主功能
      debugPrint('Widget同步失败: $e');
    }
  }

  // 调度课程提醒通知
  Future<void> _scheduleNotifications() async {
    if (!NotificationService.isSupportedPlatform ||
        (!kReleaseMode && Platform.environment.containsKey('FLUTTER_TEST'))) {
      return;
    }
    try {
      await NotificationService().scheduleFutureReminders(
        courses: _courses,
        timeSlots: _timeSlots,
        semesterStart: _semesterStart,
        maxPendingNotifications: NotificationService.defaultCoursePendingLimit,
      );
    } catch (e) {
      debugPrint('通知调度失败: $e');
    }
  }

  // 同步所有后台任务（小部件 + 通知）
  void _syncAll() {
    _dataRevision++;
    final revision = ++_syncRevision;
    final prev = _backgroundSyncQueue;
    final current = () async {
      if (prev != null) {
        try {
          await prev;
        } catch (_) {}
      }
      try {
        // DATA-18：Provider 已销毁时跳过后台小部件与通知调度
        if (_disposed || revision != _syncRevision) return;
        await Future.wait([_syncWidgetData(), _scheduleNotifications()]);
      } catch (error) {
        debugPrint('后台同步失败: $error');
      } finally {
        if (_syncRevision == revision) {
          _backgroundSyncQueue = null;
        }
      }
    }();
    if (_syncRevision == revision) {
      _backgroundSyncQueue = current;
    }
  }
}

DateTime _dateOnly(DateTime date) => DateTime(date.year, date.month, date.day);
