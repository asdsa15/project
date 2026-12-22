/// 场景自动推断（角色/情境拆分）纯函数。
///
/// 设计目标（方案 §4.2）：
/// - 角色（长期）决定首页默认视图；情境（当下：时间段 + 日程密度 + 简单行为信号）决定临时排序/快捷动作。
/// - 推断结果必须可解释：返回 reason 文案与 confidence；置信度低时回退角色默认视图，不猜。
/// - 所有推断只在本地基于传入参数完成，不触网、不上传位置。
library;

/// 长期角色。
enum LifeRole {
  student('student', '学生'),
  work('work', '工作'),
  shift('shift', '轮班'),
  family('family', '家庭'),
  personal('personal', '个人');

  const LifeRole(this.key, this.label);
  final String key;
  final String label;

  static LifeRole? fromKey(String? raw) {
    final v = (raw ?? '').trim().toLowerCase();
    for (final r in LifeRole.values) {
      if (r.key == v) return r;
    }
    return switch (v) {
      'study' || 'school' => LifeRole.student,
      'office' || 'worker' || 'intern' => LifeRole.work,
      'elder' || 'standard' => LifeRole.personal,
      _ => null,
    };
  }
}

/// 当下情境。
enum LifeContext {
  morning('morning', '早晨'),
  workTime('work', '工作时段'),
  studyTime('study', '学习时段'),
  lunch('lunch', '午间'),
  commute('commute', '通勤'),
  evening('evening', '晚间'),
  familyTime('family', '家庭时段'),
  night('night', '夜间');

  const LifeContext(this.key, this.label);
  final String key;
  final String label;
}

/// 角色推断所需信号（全部来自本地已有数据/偏好）。
class RoleSignals {
  const RoleSignals({
    this.hasShiftTemplates = false,
    this.hasCourses = false,
    this.hasHomework = false,
    this.hasExams = false,
    this.hasGrades = false,
    this.familyMemberCount = 1,
    this.hasFamilyChores = false,
    this.hasFamilyMedications = false,
    this.hasWorkProfile = false,
    this.explicitRole,
  });

  final bool hasShiftTemplates;
  final bool hasCourses;
  final bool hasHomework;
  final bool hasExams;
  final bool hasGrades;
  final int familyMemberCount;
  final bool hasFamilyChores;
  final bool hasFamilyMedications;
  final bool hasWorkProfile;

  /// 用户显式选择的角色（优先于推断）。
  final LifeRole? explicitRole;
}

/// 角色推断结果。
class RoleInference {
  const RoleInference({
    required this.role,
    required this.confidence,
    required this.reason,
    required this.explicit,
  });

  final LifeRole role;
  final double confidence;
  final String reason;
  final bool explicit;
}

/// 推断长期角色：显式优先 → 轮班 → 学生 → 家庭 → 工作 → 个人。
/// 默认不再写死 student；没有课程/作业/成绩信号时不会推断为学生。
RoleInference inferRole(RoleSignals s) {
  if (s.explicitRole != null) {
    return RoleInference(
      role: s.explicitRole!,
      confidence: 1.0,
      reason: '已在设置中选择「${s.explicitRole!.label}」',
      explicit: true,
    );
  }
  if (s.hasShiftTemplates) {
    return const RoleInference(
      role: LifeRole.shift,
      confidence: 0.9,
      reason: '检测到排班模板',
      explicit: false,
    );
  }
  if (s.hasCourses || s.hasHomework || s.hasExams || s.hasGrades) {
    return const RoleInference(
      role: LifeRole.student,
      confidence: 0.85,
      reason: '检测到课程/作业/成绩数据',
      explicit: false,
    );
  }
  if (s.familyMemberCount >= 3 || s.hasFamilyChores || s.hasFamilyMedications) {
    return const RoleInference(
      role: LifeRole.family,
      confidence: 0.75,
      reason: '检测到家庭成员/家务/用药数据',
      explicit: false,
    );
  }
  if (s.hasWorkProfile) {
    return const RoleInference(
      role: LifeRole.work,
      confidence: 0.7,
      reason: '检测到工作相关配置',
      explicit: false,
    );
  }
  return const RoleInference(
    role: LifeRole.personal,
    confidence: 0.5,
    reason: '数据不足，使用个人默认视图',
    explicit: false,
  );
}

/// 情境推断输入（时间 + 日程密度 + 简单行为信号；不涉及真实定位上传）。
class ContextInput {
  const ContextInput({
    required this.now,
    required this.role,
    this.hasClassNow = false,
    this.hasWorkScheduleNow = false,
    this.hasShiftNow = false,
    this.todosDueToday = 0,
    this.hasFamilyActivityEvening = false,
    this.isHoliday = false,
  });

  final DateTime now;
  final LifeRole role;
  final bool hasClassNow;
  final bool hasWorkScheduleNow;
  final bool hasShiftNow;
  final int todosDueToday;
  final bool hasFamilyActivityEvening;
  final bool isHoliday;
}

/// 情境推断结果。
class ContextInference {
  const ContextInference({
    required this.role,
    required this.context,
    required this.sceneKey,
    required this.confidence,
    required this.reason,
    required this.usedRoleDefault,
  });

  final LifeRole role;
  final LifeContext context;

  /// 建议生效的首页视图预设 key（student/work/shift/family/personal）。
  final String sceneKey;
  final double confidence;
  final String reason;

  /// true = 置信度不足，直接使用角色默认视图。
  final bool usedRoleDefault;
}

/// 场景 key 归一：五类场景原样，旧值/别名归一到对应场景。
/// - standard / elder / alone 等旧值归一到 personal（长辈字号由 fontScale 单独保留）；
/// - study/school → student，office/worker/intern → work，care/caregiver/parent → family。
String normalizeLifeSceneKey(String? raw) {
  final v = (raw ?? '').trim().toLowerCase();
  switch (v) {
    case 'student':
    case 'study':
    case 'school':
      return 'student';
    case 'work':
    case 'office':
    case 'worker':
    case 'intern':
      return 'work';
    case 'shift':
    case 'shift_worker':
    case 'parttime':
    case 'part_time':
    case 'night_shift':
      return 'shift';
    case 'family':
    case 'care':
    case 'caregiver':
    case 'parent':
      return 'family';
    case 'personal':
    case 'standard':
    case 'elder':
    case 'senior':
    case 'alone':
    case 'solo':
    default:
      return 'personal';
  }
}

/// 角色默认场景 key。
String roleDefaultScene(LifeRole role) => switch (role) {
      LifeRole.student => 'student',
      LifeRole.work => 'work',
      LifeRole.shift => 'shift',
      LifeRole.family => 'family',
      LifeRole.personal => 'personal',
    };

/// 情境 → 建议场景（可解释、保守）。
ContextInference inferContext(ContextInput input) {
  final now = input.now;
  final role = input.role;
  final h = now.hour + now.minute / 60.0;
  final weekend = now.weekday == DateTime.saturday || now.weekday == DateTime.sunday;
  final offDay = weekend || input.isHoliday;
  final defaultScene = roleDefaultScene(role);

  ContextInference low(LifeContext ctx, String why) => ContextInference(
        role: role,
        context: ctx,
        sceneKey: defaultScene,
        confidence: 0.4,
        reason: why,
        usedRoleDefault: true,
      );

  // 夜间 23:00–06:00：不自动切视图，保持角色默认。
  if (h >= 23 || h < 6) {
    return low(LifeContext.night, '夜间时段，保持${role.label}视图');
  }

  if (!offDay) {
    // 明确日程信号优先（本地日程密度）。
    if (input.hasShiftNow) {
      return const ContextInference(
        role: LifeRole.shift,
        context: LifeContext.workTime,
        sceneKey: 'shift',
        confidence: 0.95,
        reason: '今天有排班',
        usedRoleDefault: false,
      ).withRole(role, defaultScene);
    }
    if (h >= 6 && h < 9) {
      if (input.hasClassNow) {
        return ContextInference(
          role: role,
          context: LifeContext.studyTime,
          sceneKey: 'student',
          confidence: 0.9,
          reason: '早晨有课程安排',
          usedRoleDefault: false,
        );
      }
      return ContextInference(
        role: role,
        context: LifeContext.morning,
        sceneKey: role == LifeRole.student ? 'student' : defaultScene,
        confidence: role == LifeRole.work ? 0.65 : 0.55,
        reason: role == LifeRole.work ? '工作日上午通勤/早晨时段' : '早晨时段',
        usedRoleDefault: role != LifeRole.work && role != LifeRole.student,
      );
    }
    if (h >= 9 && h < 12) {
      if (input.hasClassNow || (role == LifeRole.student && input.todosDueToday > 0)) {
        return ContextInference(
          role: role,
          context: LifeContext.studyTime,
          sceneKey: 'student',
          confidence: 0.88,
          reason: input.hasClassNow ? '上午有课程安排' : '学生角色且今日有待办',
          usedRoleDefault: false,
        );
      }
      if (input.hasWorkScheduleNow || role == LifeRole.work) {
        return ContextInference(
          role: role,
          context: LifeContext.workTime,
          sceneKey: role == LifeRole.work ? 'work' : defaultScene,
          confidence: input.hasWorkScheduleNow ? 0.88 : 0.72,
          reason: input.hasWorkScheduleNow ? '工作日上午有日程安排' : '工作日上午时段',
          usedRoleDefault: role != LifeRole.work,
        );
      }
      return low(LifeContext.morning, '上午时段，置信度不足');
    }
    if (h >= 12 && h < 14) {
      // 午间：不强行切换，保持角色视图（低置信）。
      return low(LifeContext.lunch, '午间休息，保持${role.label}视图');
    }
    if (h >= 14 && h < 18) {
      if (input.hasClassNow || (role == LifeRole.student && input.todosDueToday > 0)) {
        return ContextInference(
          role: role,
          context: LifeContext.studyTime,
          sceneKey: 'student',
          confidence: 0.88,
          reason: input.hasClassNow ? '下午有课程安排' : '学生角色且今日有待办',
          usedRoleDefault: false,
        );
      }
      if (input.hasWorkScheduleNow || role == LifeRole.work) {
        return ContextInference(
          role: role,
          context: LifeContext.workTime,
          sceneKey: role == LifeRole.work ? 'work' : defaultScene,
          confidence: input.hasWorkScheduleNow ? 0.88 : 0.72,
          reason: input.hasWorkScheduleNow ? '工作日下午有日程安排' : '工作日下午时段',
          usedRoleDefault: role != LifeRole.work,
        );
      }
      return low(LifeContext.commute, '下午时段，置信度不足');
    }
    if (h >= 18 && h < 20) {
      return ContextInference(
        role: role,
        context: LifeContext.commute,
        sceneKey: role == LifeRole.family ? 'family' : defaultScene,
        confidence: 0.55,
        reason: '下班/放学通勤时段',
        usedRoleDefault: role != LifeRole.family,
      );
    }
    if (h >= 20 && h < 23) {
      final family = role == LifeRole.family || input.hasFamilyActivityEvening;
      return ContextInference(
        role: role,
        context: family ? LifeContext.familyTime : LifeContext.evening,
        sceneKey: family ? 'family' : defaultScene,
        confidence: input.hasFamilyActivityEvening ? 0.82 : 0.65,
        reason: input.hasFamilyActivityEvening ? '晚间有家庭互动' : (family ? '晚间家庭时段' : '晚间个人时段'),
        usedRoleDefault: !family,
      );
    }
  } else {
    // 周末/节假日。
    if (h >= 8 && h < 22) {
      if (input.hasFamilyActivityEvening || role == LifeRole.family) {
        return ContextInference(
          role: role,
          context: LifeContext.familyTime,
          sceneKey: 'family',
          confidence: 0.72,
          reason: '周末/节假日家庭时段',
          usedRoleDefault: role != LifeRole.family,
        );
      }
      return low(LifeContext.evening, '周末/节假日，保持${role.label}视图');
    }
    return low(LifeContext.night, '周末夜间，保持${role.label}视图');
  }
  return low(LifeContext.evening, '保持${role.label}视图');
}

extension on ContextInference {
  /// 辅助：当排班角色不匹配时回退到当前角色默认场景（避免学生数据误判 shift）。
  ContextInference withRole(LifeRole currentRole, String roleDefault) {
    if (currentRole == LifeRole.shift) return this;
    return ContextInference(
      role: currentRole,
      context: context,
      sceneKey: roleDefault,
      confidence: confidence,
      reason: reason,
      usedRoleDefault: true,
    );
  }
}

/// 自动切换策略（纯函数，用于 AppState 持久化学习）。
class AutoSwitchPolicy {
  const AutoSwitchPolicy({
    this.minConfidence = 0.6,
    this.disabledContexts = const <String>{},
    this.undoCounts = const <String, int>{},
  });

  final double minConfidence;

  /// 连续两次撤销后停止自动切换的情境 key 集合。
  final Set<String> disabledContexts;

  /// 情境 → 连续撤销次数。
  final Map<String, int> undoCounts;

  bool shouldSwitch(ContextInference inference, {required String currentScene}) {
    if (inference.usedRoleDefault) return false;
    if (inference.confidence < minConfidence) return false;
    if (disabledContexts.contains(inference.context.key)) return false;
    if ((undoCounts[inference.context.key] ?? 0) >= 2) return false;
    return inference.sceneKey != currentScene;
  }

  /// 记录一次撤销：同一情境连续两次撤销后禁用该情境的自动切换。
  AutoSwitchPolicy afterUndo(String contextKey) {
    final nextCounts = <String, int>{
      ...undoCounts,
      contextKey: (undoCounts[contextKey] ?? 0) + 1,
    };
    final disabled = <String>{...disabledContexts};
    if ((nextCounts[contextKey] ?? 0) >= 2) disabled.add(contextKey);
    return AutoSwitchPolicy(
      minConfidence: minConfidence,
      disabledContexts: disabled,
      undoCounts: nextCounts,
    );
  }

  /// 用户手动更改场景：视为认可当前情境，清零该情境撤销计数。
  AutoSwitchPolicy afterManualChange(String contextKey) {
    final nextCounts = <String, int>{...undoCounts}..remove(contextKey);
    final disabled = <String>{...disabledContexts}..remove(contextKey);
    return AutoSwitchPolicy(
      minConfidence: minConfidence,
      disabledContexts: disabled,
      undoCounts: nextCounts,
    );
  }
}
