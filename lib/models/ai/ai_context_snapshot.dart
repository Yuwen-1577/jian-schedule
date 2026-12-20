import '../../providers/workspace_provider.dart';
import '../course.dart';
import '../time_slot.dart';
import '../workspace/workspace_models.dart';

/// 全局 AI 只读上下文快照（从当前活跃学期与 SQLite 收集，供 Agent 工具与计划构建器使用）。
class AiContextSnapshot {
  const AiContextSnapshot({
    required this.semesterId,
    required this.semesterName,
    required this.semesterStart,
    required this.timeSlots,
    required this.subjects,
    required this.courses,
    required this.pendingTasks,
    required this.now,
    this.subjectSummaries = const [],
  });

  final String semesterId;
  final String semesterName;
  final DateTime semesterStart;
  final List<TimeSlot> timeSlots;
  final List<Subject> subjects;
  final List<Course> courses;
  final List<TaskEvent> pendingTasks;
  final DateTime now;
  final List<SubjectSummary> subjectSummaries;

  int get maxPeriod => timeSlots.isNotEmpty ? timeSlots.last.period : 12;
}
