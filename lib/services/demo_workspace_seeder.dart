import '../models/workspace/workspace_models.dart';
import '../utils/constants.dart';
import 'database_schema.dart';
import 'database_service.dart';

/// 全量体验数据生成器：清空旧数据并注入一套以「今天 = 第 13 周」为锚点的
/// 真实大学生学习工作台数据（多学期、完整周课表、DDL/考试、Markdown 速记、
/// 多题型多章节题库与预置错题本），用于全链路实机体验。
class DemoWorkspaceSeeder {
  DemoWorkspaceSeeder._();

  static const String activeSemesterId = 'sem-2026-fall';
  static const String archiveSemesterId = 'sem-2026-spring';

  static Future<String> resetAndSeedShowcase(DatabaseService dbService) async {
    final activeOwner = await dbService.getCurrentOwnerId();
    if (activeOwner != null && activeOwner.isNotEmpty) {
      throw StateError('请先退出云端账号后再载入演示工作台，避免演示数据覆盖云端真实课表');
    }
    final db = await dbService.database;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final thisMonday = normalizeSemesterStart(today);
    // 锚定当前周为第 13 周，使用纯日历减法免疫夏令时偏移（IO-03）
    final fallStart = addCalendarDays(thisMonday, -12 * 7);
    final springStart = DateTime(now.year, 3, 2);

    await db.transaction((txn) async {
      // 1. 清空旧表数据（按外键安全逆序）
      for (final table in WorkspaceDatabaseSchema.syncableTables.reversed) {
        await txn.delete(table);
      }
      await txn.delete('sync_meta');

      // 2. 写入两个学期（主体验学期 + 历史归档学期，便于测试多学期切换）
      final semesters = [
        Semester(
          id: activeSemesterId,
          name: '2026 秋季学期',
          semesterStart: fallStart,
          sortOrder: 0,
        ),
        Semester(
          id: archiveSemesterId,
          name: '2026 春季学期（已结课）',
          semesterStart: normalizeSemesterStart(springStart),
          sortOrder: 1,
        ),
      ];
      for (final s in semesters) {
        await txn.insert('semesters', s.toMap());
      }

      // 3. 写入 10 节标准大学作息时间表
      const slotTimes = [
        (1, '08:00', '08:45'),
        (2, '08:55', '09:40'),
        (3, '10:00', '10:45'),
        (4, '10:55', '11:40'),
        (5, '14:00', '14:45'),
        (6, '14:55', '15:40'),
        (7, '16:00', '16:45'),
        (8, '16:55', '17:40'),
        (9, '19:00', '19:45'),
        (10, '19:55', '20:40'),
      ];
      for (final semId in [activeSemesterId, archiveSemesterId]) {
        for (final t in slotTimes) {
          await txn.insert(
            'semester_time_slots',
            SemesterTimeSlot(
              id: 'ts-$semId-${t.$1}',
              semesterId: semId,
              period: t.$1,
              startTime: t.$2,
              endTime: t.$3,
            ).toMap(),
          );
        }
      }

      // 4. 写入 8 门本学期核心课程 + 2 门历史归档课程
      final subjects = [
        Subject(
          id: 'sub-ds',
          semesterId: activeSemesterId,
          name: '数据结构与算法',
          teacher: '陈明远教授',
          colorValue: 0xFFC97B63, // 暖陶土
          note: '期末闭卷 60% + 上机实验 30% + 平时 10%。重点掌握红黑树、图最短路与动态规划。',
        ),
        Subject(
          id: 'sub-os',
          semesterId: activeSemesterId,
          name: '操作系统原理',
          teacher: '林静雯副教授',
          colorValue: 0xFF6D9886, // 鼠尾草绿
          note: '配套 xv6 实验共 6 个 Lab，实验代码提交至校内 GitLab。',
        ),
        Subject(
          id: 'sub-net',
          semesterId: activeSemesterId,
          name: '计算机网络',
          teacher: '周文博教授',
          colorValue: 0xFF6C8EAD, // 灰雾蓝
          note: '教材《自顶向下方法》第 8 版，重点复习传输层 TCP 拥塞控制与路由算法。',
        ),
        Subject(
          id: 'sub-prob',
          semesterId: activeSemesterId,
          name: '概率论与数理统计',
          teacher: '宋雅琪讲师',
          colorValue: 0xFFC89D54, // 琥珀沙
          note: '每次课后习题周日截止；期中测验允许携带无编程功能计算器。',
        ),
        Subject(
          id: 'sub-hist',
          semesterId: activeSemesterId,
          name: '中国近现代史纲要',
          teacher: '曾泓霖副教授',
          colorValue: 0xFF9A7AA0, // 藕荷紫
          note: '期末开卷考试，建议把重要会议时间线打印成 2 页速查表。',
        ),
        Subject(
          id: 'sub-db',
          semesterId: activeSemesterId,
          name: '数据库系统概论',
          teacher: '陆启明副教授',
          colorValue: 0xFF5B8A9A, // 苍青蓝
          note: '重点掌握关系代数、范式分解、B+ 树索引及事务 MVCC 隔离级别。',
        ),
        Subject(
          id: 'sub-se',
          semesterId: activeSemesterId,
          name: '软件工程实践',
          teacher: '韩立峰高工',
          colorValue: 0xFF8A9A5B, // 橄榄苔
          note: '4 人敏捷开发小组，每两周一次 Sprint Demo 评审。',
        ),
        Subject(
          id: 'sub-ai',
          semesterId: activeSemesterId,
          name: '人工智能导论',
          teacher: '赵清扬教授',
          colorValue: 0xFFB87A86, // 玫瑰豆沙
          note: '选修课（9–16 周），考核方式为期末小论文 + PyTorch 实验。',
        ),
        // 归档学期示例课
        Subject(
          id: 'sub-arch-cpp',
          semesterId: archiveSemesterId,
          name: 'C++ 程序设计',
          teacher: '王建国教授',
          colorValue: 0xFF6C8EAD,
        ),
        Subject(
          id: 'sub-arch-dm',
          semesterId: archiveSemesterId,
          name: '离散数学',
          teacher: '李雪梅副教授',
          colorValue: 0xFF9A7AA0,
        ),
      ];
      for (final sub in subjects) {
        await txn.insert('subjects', sub.toMap());
      }

      // 5. 写入周排课（周一至周六，且确保今天所在星期有 4 节丰富排课！）
      final all16 = List.generate(16, (i) => i + 1);
      final lateWeeks = List.generate(8, (i) => i + 9); // 9–16 周
      final todayWeekday = today.weekday; // 1..7

      // 保证无论用户哪天体验，今天都有饱满的 4 节课（上午2 + 下午1 + 晚上1）
      final otherDays = [1, 2, 3, 4, 5].where((d) => d != todayWeekday).toList();
      final dA = otherDays[0];
      final dB = otherDays[1];
      final dC = otherDays[2];
      final dD = otherDays[3];
      final todaySlotDay = todayWeekday <= 5 ? todayWeekday : DateTime.friday;

      final slots = <ScheduleSlot>[
        // 今天（4 节：早 1-2、上午 3-4、下午 5-6、晚 9-10）
        ScheduleSlot(
          id: 'slot-today-1',
          subjectId: 'sub-ds',
          day: todaySlotDay,
          startPeriod: 1,
          duration: 2,
          room: '计科实验楼 405',
          activeWeeks: all16,
          reminderMinutesBefore: 15,
        ),
        ScheduleSlot(
          id: 'slot-today-2',
          subjectId: 'sub-prob',
          day: todaySlotDay,
          startPeriod: 3,
          duration: 2,
          room: '厚德楼 A202',
          activeWeeks: all16,
          reminderMinutesBefore: 15,
        ),
        ScheduleSlot(
          id: 'slot-today-3',
          subjectId: 'sub-os',
          day: todaySlotDay,
          startPeriod: 5,
          duration: 2,
          room: '致知楼 B204',
          activeWeeks: all16,
          reminderMinutesBefore: 15,
        ),
        ScheduleSlot(
          id: 'slot-today-4',
          subjectId: 'sub-se',
          day: todaySlotDay,
          startPeriod: 9,
          duration: 2,
          room: '创新工坊 201',
          activeWeeks: all16,
          reminderMinutesBefore: 15,
        ),
        // 其余工作日排课
        ScheduleSlot(
          id: 'slot-a-1',
          subjectId: 'sub-ds',
          day: dA,
          startPeriod: 1,
          duration: 2,
          room: '致知楼 A301',
          activeWeeks: all16,
        ),
        ScheduleSlot(
          id: 'slot-a-2',
          subjectId: 'sub-net',
          day: dA,
          startPeriod: 5,
          duration: 2,
          room: '博学楼 108',
          activeWeeks: all16,
        ),
        ScheduleSlot(
          id: 'slot-a-3',
          subjectId: 'sub-se',
          day: dA,
          startPeriod: 9,
          duration: 2,
          room: '创新工坊 201',
          activeWeeks: all16,
        ),
        ScheduleSlot(
          id: 'slot-b-1',
          subjectId: 'sub-os',
          day: dB,
          startPeriod: 1,
          duration: 2,
          room: '致知楼 B204',
          activeWeeks: all16,
        ),
        ScheduleSlot(
          id: 'slot-b-2',
          subjectId: 'sub-prob',
          day: dB,
          startPeriod: 3,
          duration: 2,
          room: '厚德楼 A202',
          activeWeeks: all16,
        ),
        ScheduleSlot(
          id: 'slot-b-3',
          subjectId: 'sub-db',
          day: dB,
          startPeriod: 7,
          duration: 2,
          room: '致知楼 C102',
          activeWeeks: all16,
        ),
        ScheduleSlot(
          id: 'slot-c-1',
          subjectId: 'sub-ds',
          day: dC,
          startPeriod: 3,
          duration: 2,
          room: '致知楼 A301',
          activeWeeks: all16,
        ),
        ScheduleSlot(
          id: 'slot-c-2',
          subjectId: 'sub-hist',
          day: dC,
          startPeriod: 7,
          duration: 2,
          room: '厚德楼 A107',
          activeWeeks: all16,
        ),
        ScheduleSlot(
          id: 'slot-c-3',
          subjectId: 'sub-ai',
          day: dC,
          startPeriod: 9,
          duration: 2,
          room: '致知楼 A105',
          activeWeeks: lateWeeks,
        ),
        ScheduleSlot(
          id: 'slot-d-1',
          subjectId: 'sub-net',
          day: dD,
          startPeriod: 1,
          duration: 2,
          room: '博学楼 108',
          activeWeeks: all16,
        ),
        ScheduleSlot(
          id: 'slot-d-2',
          subjectId: 'sub-os',
          day: dD,
          startPeriod: 3,
          duration: 2,
          room: '致知楼 B204',
          activeWeeks: all16,
        ),
        ScheduleSlot(
          id: 'slot-d-3',
          subjectId: 'sub-db',
          day: dD,
          startPeriod: 5,
          duration: 2,
          room: '计科实验楼 302',
          activeWeeks: all16,
        ),
        // 周六选修研讨课
        ScheduleSlot(
          id: 'slot-sat-1',
          subjectId: 'sub-ai',
          day: DateTime.saturday,
          startPeriod: 3,
          duration: 2,
          room: '致知楼 A105',
          activeWeeks: lateWeeks,
        ),
        // 归档学期排课
        ScheduleSlot(
          id: 'slot-arch-1',
          subjectId: 'sub-arch-cpp',
          day: DateTime.monday,
          startPeriod: 1,
          duration: 2,
          room: '致知楼 A102',
          activeWeeks: all16,
        ),
        ScheduleSlot(
          id: 'slot-arch-2',
          subjectId: 'sub-arch-dm',
          day: DateTime.wednesday,
          startPeriod: 3,
          duration: 2,
          room: '博学楼 205',
          activeWeeks: all16,
        ),
      ];
      for (final slot in slots) {
        await txn.insert('schedule_slots', slot.toMap());
      }

      // 6. 写入 9 条层次丰富的 DDL 与考试倒计时（覆盖今晚紧急 / 明天 / 3天后考试 / 已完成）
      final tasks = [
        TaskEvent(
          id: 'task-1',
          semesterId: activeSemesterId,
          subjectId: 'sub-ds',
          kind: TaskEventKind.ddl,
          title: '提交红黑树与 AVL 旋转实验报告',
          dueAt: DateTime(today.year, today.month, today.day, 23, 59),
          note: '需附带插入 10 万条随机数据后的树高对比图表，上传至教学平台。',
        ),
        TaskEvent(
          id: 'task-2',
          semesterId: activeSemesterId,
          subjectId: 'sub-net',
          kind: TaskEventKind.ddl,
          title: 'Wireshark 抓包分析 TCP 三次握手作业',
          dueAt: DateTime(
            today.year,
            today.month,
            today.day,
            20,
            0,
          ).add(const Duration(days: 1)),
          note: '截图标注 SEQ、ACK 序号变化及窗口大小字段。',
        ),
        TaskEvent(
          id: 'task-3',
          semesterId: activeSemesterId,
          subjectId: 'sub-prob',
          kind: TaskEventKind.exam,
          title: '概率论与数理统计期中测验',
          dueAt: DateTime(
            today.year,
            today.month,
            today.day,
            14,
            0,
          ).add(const Duration(days: 3)),
          location: '厚德楼 A202 · 座位 18',
          note: '范围：第 1–4 章（随机变量、期望与方差、常用分布）。可带科学计算器。',
        ),
        TaskEvent(
          id: 'task-4',
          semesterId: activeSemesterId,
          subjectId: 'sub-os',
          kind: TaskEventKind.ddl,
          title: '完成 xv6 页表与进程调度实验 Lab 4',
          dueAt: DateTime(
            today.year,
            today.month,
            today.day,
            23,
            59,
          ).add(const Duration(days: 4)),
          note: '通过全部 `make grade` 测试用例后 push 到 GitLab。',
        ),
        TaskEvent(
          id: 'task-5',
          semesterId: activeSemesterId,
          subjectId: 'sub-se',
          kind: TaskEventKind.ddl,
          title: 'Sprint 3 迭代评审：准备可运行 Demo',
          dueAt: DateTime(
            today.year,
            today.month,
            today.day,
            18,
            0,
          ).add(const Duration(days: 6)),
          note: '整理架构图、接口文档并录制 2 分钟备用演示视频。',
        ),
        TaskEvent(
          id: 'task-6',
          semesterId: activeSemesterId,
          subjectId: 'sub-db',
          kind: TaskEventKind.exam,
          title: '数据库系统概论上机考核（SQL + 事务）',
          dueAt: DateTime(
            today.year,
            today.month,
            today.day,
            9,
            0,
          ).add(const Duration(days: 12)),
          location: '计科实验楼 302',
          note: '考查多表连接、窗口函数、触发器以及隔离级别并发异常分析。',
        ),
        TaskEvent(
          id: 'task-7',
          semesterId: activeSemesterId,
          subjectId: 'sub-hist',
          kind: TaskEventKind.exam,
          title: '中国近现代史纲要期末开卷考试',
          dueAt: DateTime(
            today.year,
            today.month,
            today.day,
            14,
            30,
          ).add(const Duration(days: 18)),
          location: '厚德楼 A107',
          note: '开卷，携带纸质教材与整理好的重大会议时间线笔记。',
        ),
        TaskEvent(
          id: 'task-8',
          semesterId: activeSemesterId,
          subjectId: 'sub-db',
          kind: TaskEventKind.ddl,
          title: '完成 B+ 树索引性能对比小测',
          dueAt: DateTime(
            today.year,
            today.month,
            today.day,
            22,
            0,
          ).subtract(const Duration(days: 1)),
          isDone: true,
        ),
        TaskEvent(
          id: 'task-9',
          semesterId: activeSemesterId,
          subjectId: 'sub-hist',
          kind: TaskEventKind.ddl,
          title: '提交第 10 周纲要课堂思考题',
          dueAt: DateTime(
            today.year,
            today.month,
            today.day,
            18,
            0,
          ).subtract(const Duration(days: 3)),
          isDone: true,
        ),
      ];
      for (final task in tasks) {
        await txn.insert('task_events', task.toMap());
      }

      // 7. 写入 7 篇高质量 Markdown 课堂速记与期末提纲
      final notes = [
        CourseNote(
          id: 'note-ds-1',
          subjectId: 'sub-ds',
          title: '高频排序算法复杂度与稳定性速查表',
          isPinned: true,
          markdown: '''# 高频排序算法核心结论

> 记忆口诀：**「快希选堆」不稳定**，其余经典基础排序（冒泡、直接插入、归并、基数）均可稳定。

## 时间复杂度对比
- **快速排序**：平均 `O(n log n)`，最坏 `O(n^2)`（已有序且选端点作基准），空间 `O(log n)`。
- **归并排序**：最好/平均/最坏均为 `O(n log n)`，**稳定**，辅助空间 `O(n)`。
- **堆排序**：始终 `O(n log n)`，原地排序 `O(1)`，适合 **Top-K 问题**。
- **直接插入排序**：基本有序时接近 `O(n)`，小规模子数组常作为快排底层优化。

## 期末易错点
- 建堆（Floyd 自底向上）的精确时间复杂度是 **`O(n)`** 而非 `O(n log n)`。
- 比较类排序的下界由决策树高度决定，至少需要 `Ω(n log n)` 次比较。''',
        ),
        CourseNote(
          id: 'note-ds-2',
          subjectId: 'sub-ds',
          title: '红黑树与 B+ 树核心对比提纲',
          markdown: '''# 红黑树 vs B+ 树

## 红黑树 5 条性质
- 节点非红即黑；根节点必黑；所有叶子 `NIL` 为黑。
- **不能出现连续两个红节点**。
- 任意节点到其所有后代 `NIL` 路径上的**黑高相同**。

> 结论：最长路径不超过最短路径的 2 倍，查询与修改严格 `O(log n)`，旋转次数上界为常数 `O(1)`。

## 为什么数据库用 B+ 树而不是红黑树？
- **降低磁盘 I/O 次数**：B+ 树高扇出、矮胖（3 层即可存千万级记录）。
- **范围查询友好**：叶子节点通过双向链表串联，顺序扫描极快。''',
        ),
        CourseNote(
          id: 'note-os-1',
          subjectId: 'sub-os',
          title: '进程调度、死锁与虚拟内存期末精要',
          isPinned: true,
          markdown: '''# 操作系统核心考点提纲

## 一、死锁产生的 4 个必要条件
- **互斥条件**：资源一次只能被一个进程独占。
- **占有并等待**：已持有资源的同时等待其他资源。
- **不可抢占**：已分配资源不能强行剥夺。
- **循环等待**：存在进程资源的闭环等待链。

> 银行家算法通过**安全性检查**确保系统始终处于安全状态，属于「死锁避免」。

## 二、虚拟内存与页面置换
- `TLB`（快表）本质是页表的高速缓存，命中时无需二次访存。
- **Belady 异常**只出现在 `FIFO` 算法中；`LRU` 与 `OPT` 属于栈算法，不会发生 Belady 异常。
- **抖动（Thrashing）**根因是驻留集小于进程工作集，可通过工作集模型控制多道程序度缓解。''',
        ),
        CourseNote(
          id: 'note-os-2',
          subjectId: 'sub-os',
          title: 'xv6 Lab 4 页表实验踩坑记录',
          markdown: '''# xv6 Sv39 三级页表笔记

- RISC-V Sv39 虚拟地址使用低 **39 位**：`9 + 9 + 9` 三级页目录索引 + `12 位` 页内偏移（4KB 页）。
- 标志位重点：`PTE_V` 有效、`PTE_R/W/X` 读写执行权限、`PTE_U` 用户态可访问。
- 修改页表后别忘调用 `sfence_vma()` 刷新 TLB！''',
        ),
        CourseNote(
          id: 'note-net-1',
          subjectId: 'sub-net',
          title: 'TCP 拥塞控制与 HTTP/3 核心考点',
          isPinned: true,
          markdown: '''# TCP 拥塞控制四大阶段

- **慢启动**：`cwnd` 从 1 MSS 起步，每经过一个 RTT **指数翻倍**，直到达到 `ssthresh`。
- **拥塞避免**：超过 `ssthresh` 后，每个 RTT `cwnd` **线性 +1**。
- **快重传**：收到 **3 个冗余 ACK** 立刻重传丢失报文，无需等超时定时器。
- **快恢复**：发生 3 个冗余 ACK 时 `ssthresh = cwnd / 2`，`cwnd` 置为新 `ssthresh` 后进入拥塞避免（超时则直接打回 1 MSS）。

> 区分：**流量控制**通过接收窗口 `rwnd` 保护接收方；**拥塞控制**通过 `cwnd` 保护整个网络。''',
        ),
        CourseNote(
          id: 'note-hist-1',
          subjectId: 'sub-hist',
          title: '重大历史转折会议与时间线速记',
          isPinned: true,
          markdown: '''# 纲要高频转折会议速查

- **1927.8.7 八七会议**：确定土地革命和武装反抗国民党反动派的总方针，提出「政权是由枪杆子中取得的」。
- **1935.1 遵义会议**：生死攸关的转折点，集中解决军事与组织问题，确立毛泽东在党中央和红军的领导地位。
- **1945.4 中共七大**：确立毛泽东思想为党的指导思想。
- **1978.12 十一届三中全会**：开启改革开放和社会主义现代化建设新时期。

> 答题模板：背景（历史危机/现实需要）→ 核心决议 → 历史转折意义。''',
        ),
        CourseNote(
          id: 'note-db-1',
          subjectId: 'sub-db',
          title: '事务 ACID、隔离级别与 MVCC 机制',
          isPinned: true,
          markdown: '''# 数据库事务与隔离级别

## ACID 四特性实现手段
- **原子性 (A)**：`Undo Log` 回滚日志。
- **持久性 (D)**：`Redo Log` 重做日志（WAL 预写日志）。
- **隔离性 (I)**：锁机制 + `MVCC` 多版本并发控制。
- **一致性 (C)**：由 A、I、D 与业务约束共同保障。

## 四大隔离级别能解决的并发异常
- `Read Uncommitted`：脏读、不可重复读、幻读均可能发生。
- `Read Committed`：解决**脏读**（Oracle / PostgreSQL 默认）。
- `Repeatable Read`：解决脏读、**不可重复读**（InnoDB 配合间隙锁基本解决幻读）。
- `Serializable`：完全串行化，吞吐最低。''',
        ),
      ];
      for (final note in notes) {
        await txn.insert('course_notes', note.toMap());
      }

      // 8. 写入 26 道多学科、多章节、覆盖全部 4 种题型的刷题组（含 6 道预置错题）
      final questions = <QuizQuestion>[
        // ── 数据结构与算法（8 题，3 章节，含 2 道错题） ──
        QuizQuestion(
          id: 'q-ds-1',
          subjectId: 'sub-ds',
          chapter: '树与图',
          kind: QuizQuestionKind.single,
          stem: '二叉搜索树（BST）进行哪种遍历可以得到严格递增的有序序列？',
          options: const {'A': '前序遍历', 'B': '中序遍历', 'C': '后序遍历', 'D': '层序遍历'},
          answer: 'B',
          explanation: 'BST 满足「左子树 < 根节点 < 右子树」，因此中序遍历（左-根-右）天然输出递增序列。',
        ),
        QuizQuestion(
          id: 'q-ds-2',
          subjectId: 'sub-ds',
          chapter: '树与图',
          kind: QuizQuestionKind.multi,
          stem: '关于 Dijkstra 单源最短路径算法，以下说法正确的有哪些？',
          options: const {
            'A': '适用于所有边权非负的有向图或无向图',
            'B': '可以正确处理存在负权边但无负环的图',
            'C': '使用二叉堆优化后时间复杂度为 O((V+E) log V)',
            'D': '本质上属于贪心算法思想',
          },
          answer: 'ACD',
          explanation: 'Dijkstra 依赖贪心性质，一旦出现负权边可能使已确定的最短路失效；含负权边应使用 Bellman-Ford 或 SPFA。',
        ),
        QuizQuestion(
          id: 'q-ds-3',
          subjectId: 'sub-ds',
          chapter: '排序与查找',
          kind: QuizQuestionKind.single,
          stem: '在下列排序算法中，哪一种在最坏情况下仍能保证时间复杂度为 O(n log n) 且是稳定排序？',
          options: const {'A': '快速排序', 'B': '堆排序', 'C': '归并排序', 'D': '希尔排序'},
          answer: 'C',
          explanation: '快排最坏 O(n^2) 且不稳定；堆排序虽最坏 O(n log n) 但不稳定；归并排序稳定且始终 O(n log n)。',
        ),
        QuizQuestion(
          id: 'q-ds-4',
          subjectId: 'sub-ds',
          chapter: '排序与查找',
          kind: QuizQuestionKind.judge,
          stem: '对包含 n 个元素的数组采用 Floyd 自底向上方式原地建堆，其时间复杂度为 O(n log n)。',
          options: const {'T': '正确', 'F': '错误'},
          answer: 'F',
          explanation: '错误！越靠近底部的节点数量越多但下沉高度越低，级数求和后精确上界为线性时间 O(n)。',
        ),
        QuizQuestion(
          id: 'q-ds-5',
          subjectId: 'sub-ds',
          chapter: '排序与查找',
          kind: QuizQuestionKind.flashcard,
          stem: '为什么红黑树在工程库（如 C++ std::map、Java TreeMap）中比 AVL 树更常用？',
          answer:
              'AVL 树追求严格平衡（高度差 ≤ 1），插入/删除后可能触发 O(log n) 次旋转；红黑树放宽为黑高平衡，插入最多 2 次、删除最多 3 次旋转，在频繁修改场景下综合性能更稳。',
        ),
        QuizQuestion(
          id: 'q-ds-6',
          subjectId: 'sub-ds',
          chapter: '动态规划',
          kind: QuizQuestionKind.single,
          stem: '0-1 背包问题采用一维滚动数组进行空间优化时，内层容量遍历的顺序应当是？',
          options: const {
            'A': '从 0 到 V 正序遍历',
            'B': '从 V 到 w[i] 逆序遍历',
            'C': '先偶数后奇数遍历',
            'D': '正序逆序结果完全一致',
          },
          answer: 'B',
          explanation: '0-1 背包每件物品只能选一次，逆序遍历确保 dp[j - w[i]] 取到的是上一轮（尚未放入第 i 件物品）的状态；完全背包才用正序。',
        ),
        QuizQuestion(
          id: 'q-ds-7',
          subjectId: 'sub-ds',
          chapter: '动态规划',
          kind: QuizQuestionKind.multi,
          stem: '适用动态规划求解的问题通常具备哪两个核心特征？',
          options: const {'A': '最优子结构', 'B': '重叠子问题', 'C': '无向连通性', 'D': '单调栈性质'},
          answer: 'AB',
          explanation: '最优子结构保证局部最优能推导全局最优，重叠子问题保证记忆化/填表相比纯递归能显著剪枝。',
        ),
        QuizQuestion(
          id: 'q-ds-8',
          subjectId: 'sub-ds',
          chapter: '树与图',
          kind: QuizQuestionKind.flashcard,
          stem: '判断有向无环图（DAG）拓扑排序是否唯一的充要条件是什么？',
          answer: '在 Kahn 算法（入度队列）执行的每一步中，当前入度为 0 的候选队列里始终恰好只有 1 个顶点。',
        ),

        // ── 操作系统原理（7 题，2 章节，含 2 道错题） ──
        QuizQuestion(
          id: 'q-os-1',
          subjectId: 'sub-os',
          chapter: '进程与同步',
          kind: QuizQuestionKind.multi,
          stem: '产生系统死锁必须同时满足的四个必要条件包括哪些？',
          options: const {'A': '互斥条件', 'B': '占有并等待', 'C': '不可抢占', 'D': '循环等待'},
          answer: 'ABCD',
          explanation: '四者缺一不可；破坏任意一个条件即可实现「死锁预防」。',
        ),
        QuizQuestion(
          id: 'q-os-2',
          subjectId: 'sub-os',
          chapter: '进程与同步',
          kind: QuizQuestionKind.single,
          stem: '在短作业优先（SJF）调度算法中，当新到达的进程剩余时间比当前运行进程更短时立刻抢占，该算法称为？',
          options: const {'A': '时间片轮转（RR）', 'B': '最短剩余时间优先（SRTF）', 'C': '高响应比优先（HRRN）', 'D': '多级反馈队列'},
          answer: 'B',
          explanation: 'SRTF 是 SJF 的抢占式版本，在所有调度算法中拥有理论最小平均等待时间。',
        ),
        QuizQuestion(
          id: 'q-os-3',
          subjectId: 'sub-os',
          chapter: '进程与同步',
          kind: QuizQuestionKind.judge,
          stem: '同一进程内的多个线程共享堆内存、打开文件描述符以及各自独立的线程栈。',
          options: const {'T': '正确', 'F': '错误'},
          answer: 'F',
          explanation: '前半句正确，但**线程栈（Stack）和寄存器上下文是每个线程私有的**，并不共享！',
        ),
        QuizQuestion(
          id: 'q-os-4',
          subjectId: 'sub-os',
          chapter: '内存管理',
          kind: QuizQuestionKind.single,
          stem: '在页面置换算法中，分配给进程的物理页框数增加却导致缺页率反而上升的现象（Belady 异常）可能出现在？',
          options: const {'A': 'OPT 最佳置换', 'B': 'LRU 最近最久未使用', 'C': 'FIFO 先进先出', 'D': '所有置换算法'},
          answer: 'C',
          explanation: 'FIFO 不满足栈包含性，是经典的可能产生 Belady 异常的置换算法。',
        ),
        QuizQuestion(
          id: 'q-os-5',
          subjectId: 'sub-os',
          chapter: '内存管理',
          kind: QuizQuestionKind.single,
          stem: '某系统采用分页存储管理，页面大小为 4KB，逻辑地址为 32 位，则页内偏移量占多少位？',
          options: const {'A': '10 位', 'B': '12 位', 'C': '16 位', 'D': '20 位'},
          answer: 'B',
          explanation: '4KB = 4096B = 2^12 B，因此页内偏移占低 12 位，页号占高 20 位。',
        ),
        QuizQuestion(
          id: 'q-os-6',
          subjectId: 'sub-os',
          chapter: '内存管理',
          kind: QuizQuestionKind.flashcard,
          stem: '解释什么是「写时复制（Copy-on-Write, COW）」及其在 fork() 中的作用？',
          answer:
              'fork() 创建子进程时不立即拷贝父进程的全部物理内存页，而是让父子页表指向同一批只读物理页；只有当任意一方尝试写入某页触发缺页异常时，内核才真正复制该页，大幅加速进程创建。',
        ),
        QuizQuestion(
          id: 'q-os-7',
          subjectId: 'sub-os',
          chapter: '进程与同步',
          kind: QuizQuestionKind.flashcard,
          stem: '信号量 P（wait）操作和 V（signal）操作分别做什么？为什么必须原子执行？',
          answer:
              'P 操作将信号量减 1，若结果 < 0 则阻塞当前进程；V 操作将信号量加 1，若结果 ≤ 0 则唤醒一个等待进程。若非原子执行，并发修改计数器会导致竞态条件与死锁/漏唤醒。',
        ),

        // ── 计算机网络（6 题，2 章节，含 1 道错题） ──
        QuizQuestion(
          id: 'q-net-1',
          subjectId: 'sub-net',
          chapter: '传输层 TCP/UDP',
          kind: QuizQuestionKind.single,
          stem: 'TCP 建立连接采用三次握手，客户端发出第三次握手（ACK）后进入什么状态？',
          options: const {'A': 'SYN_SENT', 'B': 'SYN_RCVD', 'C': 'ESTABLISHED', 'D': 'TIME_WAIT'},
          answer: 'C',
          explanation: '客户端收到服务端 SYN+ACK 并回复第三次 ACK 后立即进入 ESTABLISHED 状态，服务端收到该 ACK 后也进入 ESTABLISHED。',
        ),
        QuizQuestion(
          id: 'q-net-2',
          subjectId: 'sub-net',
          chapter: '传输层 TCP/UDP',
          kind: QuizQuestionKind.single,
          stem: 'TCP 拥塞控制中，当发送方连续收到 3 个冗余 ACK 时，Reno 算法会将 cwnd 调整为？',
          options: const {'A': '重置为 1 MSS', 'B': '减半并进入快恢复', 'C': '保持不变', 'D': '翻倍进入慢启动'},
          answer: 'B',
          explanation: '3 个冗余 ACK 说明网络仍有报文能送达（轻度拥塞），Reno 将 ssthresh 与 cwnd 减半进入快恢复；只有超时才打回 1 MSS。',
        ),
        QuizQuestion(
          id: 'q-net-3',
          subjectId: 'sub-net',
          chapter: '传输层 TCP/UDP',
          kind: QuizQuestionKind.flashcard,
          stem: 'TCP 主动关闭方为什么必须经过 2MSL 的 TIME_WAIT 状态？',
          answer:
              '两个原因：1) 确保最后一个 ACK 丢失时能收到对方重发的 FIN 并再次确认；2) 让本次连接在网络中残留的延迟报文段全部自然消逝，防止干扰后续复用同一四元组的新连接。',
        ),
        QuizQuestion(
          id: 'q-net-4',
          subjectId: 'sub-net',
          chapter: '应用层 HTTP',
          kind: QuizQuestionKind.multi,
          stem: '相比 HTTP/1.1，HTTP/2 引入了哪些关键性能优化特性？',
          options: const {'A': '二进制分帧与多路复用', 'B': 'HPACK 头部压缩', 'C': '底层改用 UDP/QUIC 协议', 'D': '服务器推送（Server Push）'},
          answer: 'ABD',
          explanation: 'HTTP/2 底层依然基于 TCP；底层切换到 UDP + QUIC 彻底解决传输层队头阻塞的是 HTTP/3。',
        ),
        QuizQuestion(
          id: 'q-net-5',
          subjectId: 'sub-net',
          chapter: '应用层 HTTP',
          kind: QuizQuestionKind.judge,
          stem: 'HTTPS 在传输数据阶段全程使用非对称加密（如 RSA）来保证最高安全性。',
          options: const {'T': '正确', 'F': '错误'},
          answer: 'F',
          explanation: '错误！非对称加密计算开销极高，仅用于 TLS 握手阶段的身份认证与会话密钥协商；实际业务数据均采用对称加密（如 AES-GCM）。',
        ),
        QuizQuestion(
          id: 'q-net-6',
          subjectId: 'sub-net',
          chapter: '应用层 HTTP',
          kind: QuizQuestionKind.single,
          stem: 'HTTP 状态码 304 Not Modified 的主要作用是？',
          options: const {'A': '永久重定向到新 URL', 'B': '告知客户端本地缓存仍有效，无需重传响应体', 'C': '请求资源需要身份认证', 'D': '服务器内部错误'},
          answer: 'B',
          explanation: '配合 ETag / If-None-Match 或 Last-Modified 实现协商缓存，极大节省带宽。',
        ),

        // ── 中国近现代史纲要（5 题，2 章节，含 1 道错题） ──
        QuizQuestion(
          id: 'q-hist-1',
          subjectId: 'sub-hist',
          chapter: '新民主主义革命',
          kind: QuizQuestionKind.single,
          stem: '标志着中国新民主主义革命伟大开端的历史事件是？',
          options: const {'A': '辛亥革命', 'B': '新文化运动', 'C': '五四运动', 'D': '中共一大召开'},
          answer: 'C',
          explanation: '1919 年五四运动中，中国工人阶级首次以独立政治力量登上历史舞台，成为新民主主义革命的开端。',
        ),
        QuizQuestion(
          id: 'q-hist-2',
          subjectId: 'sub-hist',
          chapter: '新民主主义革命',
          kind: QuizQuestionKind.single,
          stem: '中国共产党历史上生死攸关的转折点会议是？',
          options: const {'A': '八七会议', 'B': '古田会议', 'C': '遵义会议', 'D': '瓦窑堡会议'},
          answer: 'C',
          explanation: '1935 年 1 月遵义会议挽救了党、挽救了红军、挽救了中国革命，是党的历史上生死攸关的转折点。',
        ),
        QuizQuestion(
          id: 'q-hist-3',
          subjectId: 'sub-hist',
          chapter: '新民主主义革命',
          kind: QuizQuestionKind.multi,
          stem: '1945 年中共七大上，毛泽东总结的中国共产党区别于其他政党的三大优良作风是？',
          options: const {'A': '理论和实践相结合', 'B': '和人民群众紧密地联系在一起', 'C': '自我批评', 'D': '独立自主、自力更生'},
          answer: 'ABC',
          explanation: '三大优良作风：理论联系实际、密切联系群众、批评与自我批评。',
        ),
        QuizQuestion(
          id: 'q-hist-4',
          subjectId: 'sub-hist',
          chapter: '改革开放与新时代',
          kind: QuizQuestionKind.single,
          stem: '开启我国改革开放和社会主义现代化建设新时期的标志性会议是？',
          options: const {'A': '中共八大', 'B': '十一届三中全会', 'C': '中共十二大', 'D': '十四届三中全会'},
          answer: 'B',
          explanation: '1978 年 12 月十一届三中全会作出把工作中心转移到经济建设上来、实行改革开放的历史性决策。',
        ),
        QuizQuestion(
          id: 'q-hist-5',
          subjectId: 'sub-hist',
          chapter: '改革开放与新时代',
          kind: QuizQuestionKind.flashcard,
          stem: '简述 1927 年「八七会议」与「古田会议」各自解决的核心历史课题。',
          answer:
              '八七会议（1927.8）彻底清算陈独秀右倾机会主义错误，确定土地革命和武装反抗总方针；古田会议（1929.12）确立「思想建党、政治建军」原则，解决了如何把以农民为主体的军队建设成无产阶级新型人民军队的问题。',
        ),
      ];
      for (final q in questions) {
        await txn.insert('quiz_questions', q.toMap());
      }

      // 9. 预置 6 条错题作答记录，直接点亮各门课的「错题攻坚（仅刷错题）」模式
      const seededWrongIds = [
        ('q-ds-2', 2),
        ('q-ds-4', 1),
        ('q-os-3', 1),
        ('q-os-4', 1),
        ('q-net-2', 1),
        ('q-hist-3', 1),
      ];
      for (final item in seededWrongIds) {
        await txn.insert(
          'quiz_attempts',
          QuizAttempt(
            id: 'att-${item.$1}',
            questionId: item.$1,
            isWrong: true,
            wrongCount: item.$2,
            correctCount: 0,
            lastReviewedAt: now.subtract(const Duration(hours: 6)),
          ).toMap(),
        );
      }
    });

    return activeSemesterId;
  }
}
