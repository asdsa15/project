/// 房贷/车贷等额本息、等额本金与提前还款测算纯函数（无依赖，可单测）。
///
/// 金额单位统一为元；年利率用百分数（例如 4.2 表示 4.2%）。
library;

double _round2(double v) => (v * 100).roundToDouble() / 100;

enum LoanMethod {
  equalInstallment('等额本息'),
  equalPrincipal('等额本金');

  const LoanMethod(this.label);
  final String label;
}

class LoanScheduleEntry {
  const LoanScheduleEntry({
    required this.month,
    required this.payment,
    required this.interest,
    required this.principal,
    required this.remaining,
  });

  final int month;
  final double payment;
  final double interest;
  final double principal;
  final double remaining;
}

class LoanSimulation {
  const LoanSimulation({
    required this.method,
    required this.principal,
    required this.annualRatePct,
    required this.months,
    required this.entries,
    required this.totalInterest,
    required this.totalPayment,
    required this.firstPayment,
    required this.lastPayment,
  });

  final LoanMethod method;
  final double principal;
  final double annualRatePct;
  final int months;
  final List<LoanScheduleEntry> entries;
  final double totalInterest;
  final double totalPayment;
  final double firstPayment;
  final double lastPayment;

  int get actualMonths => entries.length;
}

/// 等额本息月供。
double equalInstallmentPayment({
  required double principal,
  required double annualRatePct,
  required int months,
}) {
  if (principal <= 0 || months <= 0) return 0;
  final r = annualRatePct / 100.0 / 12.0;
  if (r <= 0) return _round2(principal / months);
  final factor = _pow(1 + r, months);
  return _round2(principal * r * factor / (factor - 1));
}

/// 等额本金首月月供（之后逐月递减）。
double equalPrincipalFirstPayment({
  required double principal,
  required double annualRatePct,
  required int months,
}) {
  if (principal <= 0 || months <= 0) return 0;
  final r = annualRatePct / 100.0 / 12.0;
  return _round2(principal / months + principal * r);
}

/// 等额本金末月月供。
double equalPrincipalLastPayment({
  required double principal,
  required double annualRatePct,
  required int months,
}) {
  if (principal <= 0 || months <= 0) return 0;
  final r = annualRatePct / 100.0 / 12.0;
  final p = principal / months;
  return _round2(p + p * r);
}

double _pow(double base, int exp) {
  var result = 1.0;
  var b = base;
  var e = exp;
  while (e > 0) {
    if (e.isOdd) result *= b;
    b *= b;
    e >>= 1;
  }
  return result;
}

/// 生成还款计划；支持 `extraMonthly` 每月额外还本金（等额本息保持月供不变缩短期限或直接冲减？
/// 这里按“月供不变、缩短期限”的常见提前还款方式：每月还款额仍为原月供，额外部分视为追加本金，
/// 从而更快还清；`lumpAtMonth` 在指定月份（1-based）额外一次还本 `lumpAmount`。
LoanSimulation simulateLoan({
  required double principal,
  required double annualRatePct,
  required int months,
  LoanMethod method = LoanMethod.equalInstallment,
  double extraMonthly = 0,
  int? lumpAtMonth,
  double lumpAmount = 0,
}) {
  final p0 = principal.isFinite && principal > 0 ? principal : 0.0;
  final n = months > 0 ? months : 0;
  final rate = annualRatePct.isFinite && annualRatePct >= 0 ? annualRatePct : 0.0;
  final r = rate / 100.0 / 12.0;
  if (p0 <= 0 || n <= 0) {
    return LoanSimulation(
      method: method,
      principal: p0,
      annualRatePct: rate,
      months: n,
      entries: const <LoanScheduleEntry>[],
      totalInterest: 0,
      totalPayment: 0,
      firstPayment: 0,
      lastPayment: 0,
    );
  }
  final entries = <LoanScheduleEntry>[];
  var remaining = p0;
  double totalInterest = 0;
  double totalPayment = 0;

  if (method == LoanMethod.equalInstallment) {
    // 内部用未舍入的 exact 值推进，输出时再保留到分，避免 360 期累计舍入误差导致末期金额漂移。
    final basePaymentExact = r <= 0
        ? p0 / n
        : p0 * r * _pow(1 + r, n) / (_pow(1 + r, n) - 1);
    var remainingExact = p0;
    var month = 0;
    while (remainingExact > 0.005 && month < n) {
      month += 1;
      final interestExact = remainingExact * r;
      var principalExact = basePaymentExact - interestExact;
      if (lumpAtMonth == month && lumpAmount > 0) {
        principalExact += lumpAmount;
      }
      if (extraMonthly > 0) principalExact += extraMonthly;
      if (principalExact <= 0 && r > 0) principalExact = basePaymentExact - interestExact;
      if (principalExact > remainingExact) principalExact = remainingExact;
      remainingExact -= principalExact;
      final interest = _round2(interestExact);
      final principalPart = _round2(principalExact);
      final payment = _round2(principalPart + interest);
      final remainingOut = _round2(remainingExact < 0 ? 0 : remainingExact);
      totalInterest += interest;
      totalPayment += payment;
      entries.add(
        LoanScheduleEntry(
          month: month,
          payment: payment,
          interest: interest,
          principal: principalPart,
          remaining: remainingOut,
        ),
      );
      if (remainingExact <= 0.005) break;
    }
    // 输出舍入后若最后一期仍有极少的剩余（≤ 几分钱），并入最后一期并清零。
    if (remainingExact > 0.000001 && entries.isNotEmpty) {
      final last = entries.removeLast();
      final addPrincipal = _round2(remainingExact);
      final newPrincipal = _round2(last.principal + addPrincipal);
      final newPayment = _round2(newPrincipal + last.interest);
      totalPayment = _round2(totalPayment - last.payment + newPayment);
      entries.add(
        LoanScheduleEntry(
          month: last.month,
          payment: newPayment,
          interest: last.interest,
          principal: newPrincipal,
          remaining: 0,
        ),
      );
    } else if (entries.isNotEmpty && entries.last.remaining != 0) {
      final last = entries.removeLast();
      entries.add(
        LoanScheduleEntry(
          month: last.month,
          payment: last.payment,
          interest: last.interest,
          principal: last.principal,
          remaining: 0,
        ),
      );
    }
  } else {
    final monthlyPrincipal = p0 / n;
    for (var month = 1; month <= n; month++) {
      if (remaining <= 0.005) break;
      final interest = _round2(remaining * r);
      var principalPart = _round2(monthlyPrincipal);
      if (lumpAtMonth == month && lumpAmount > 0) principalPart += lumpAmount;
      if (extraMonthly > 0) principalPart += extraMonthly;
      // 等额本金在 n 期内固定本金，额外提前还款可缩短期限。
      if (principalPart > remaining) principalPart = _round2(remaining);
      final payment = _round2(principalPart + interest);
      remaining = _round2(remaining - principalPart);
      if (remaining < 0) remaining = 0;
      totalInterest += interest;
      totalPayment += payment;
      entries.add(
        LoanScheduleEntry(
          month: month,
          payment: payment,
          interest: interest,
          principal: principalPart,
          remaining: remaining,
        ),
      );
      if (remaining <= 0.005) break;
    }
  }

  return LoanSimulation(
    method: method,
    principal: p0,
    annualRatePct: rate,
    months: n,
    entries: entries,
    totalInterest: _round2(totalInterest),
    totalPayment: _round2(totalPayment),
    firstPayment: entries.isEmpty ? 0 : entries.first.payment,
    lastPayment: entries.isEmpty ? 0 : entries.last.payment,
  );
}

class EarlyRepaymentPreview {
  const EarlyRepaymentPreview({
    required this.baseline,
    required this.accelerated,
    required this.interestSaved,
    required this.monthsSaved,
  });

  final LoanSimulation baseline;
  final LoanSimulation accelerated;
  final double interestSaved;
  final int monthsSaved;
}

/// 提前还款测算：返回基准 vs 提前还款后的总利息差与缩短月数。
EarlyRepaymentPreview earlyRepaymentPreview({
  required double principal,
  required double annualRatePct,
  required int months,
  LoanMethod method = LoanMethod.equalInstallment,
  double extraMonthly = 0,
  int? lumpAtMonth,
  double lumpAmount = 0,
}) {
  final baseline = simulateLoan(
    principal: principal,
    annualRatePct: annualRatePct,
    months: months,
    method: method,
  );
  final accelerated = simulateLoan(
    principal: principal,
    annualRatePct: annualRatePct,
    months: months,
    method: method,
    extraMonthly: extraMonthly,
    lumpAtMonth: lumpAtMonth,
    lumpAmount: lumpAmount,
  );
  return EarlyRepaymentPreview(
    baseline: baseline,
    accelerated: accelerated,
    interestSaved: _round2(baseline.totalInterest - accelerated.totalInterest),
    monthsSaved: baseline.actualMonths - accelerated.actualMonths,
  );
}

/// 已还若干期后的剩余本金（等额本息/等额本金统一直算）。
double remainingPrincipalAfter({
  required double principal,
  required double annualRatePct,
  required int months,
  required int paidMonths,
  LoanMethod method = LoanMethod.equalInstallment,
}) {
  if (principal <= 0 || months <= 0 || paidMonths <= 0) return _round2(principal < 0 ? 0 : principal);
  if (paidMonths >= months) return 0;
  if (method == LoanMethod.equalPrincipal) {
    return _round2(principal * (months - paidMonths) / months);
  }
  final r = annualRatePct / 100.0 / 12.0;
  if (r <= 0) return _round2(principal * (months - paidMonths) / months);
  final payment = equalInstallmentPayment(principal: principal, annualRatePct: annualRatePct, months: months);
  final factorPaid = _pow(1 + r, paidMonths);
  final remaining = principal * factorPaid - payment * (factorPaid - 1) / r;
  return _round2(remaining < 0 ? 0 : remaining);
}
