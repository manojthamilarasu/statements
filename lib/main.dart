import 'dart:io';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:telephony/telephony.dart';

/// Infer bank name
String _inferBankName(String address, String body) {
  final a = address.toUpperCase();
  final b = body.toLowerCase();

  if (a.contains('AXIS') || b.contains('axis')) return 'Axis Bank';
  if (a.contains('HDFC') || b.contains('hdfc')) return 'HDFC Bank';
  if (a.contains('ICICI') || b.contains('icici')) return 'ICICI Bank';
  if (a.contains('SBI') || b.contains('state bank')) return 'SBI';
  if (a.contains('KOTAK') || b.contains('kotak')) return 'Kotak Bank';
  if (a.contains('YES') || b.contains('yes bank')) return 'Yes Bank';

  return address;
}

/// Debit keywords
bool _isDebitMessage(SmsMessage msg) {
  final body = (msg.body ?? '').toLowerCase();

  /// 1️⃣ Ignore failed / declined transactions
  final failureRegex = RegExp(
    r'\b(failed|declined|unsuccessful|reversed|reversal|cancelled|canceled|not processed|could not be completed)\b',
  );

  if (failureRegex.hasMatch(body)) {
    return false;
  }

  /// 2️⃣ Detect debit transactions
  final debitRegex = RegExp(
    r'\b(debited|spent|paid|purchase|withdrawn|deducted|dr)\b',
  );

  return debitRegex.hasMatch(body);
}

/// Amount parser
double? _parseAmount(String text) {
  final normalized = text.replaceAll(',', '');

  final patterns = [
    RegExp(r'(?:rs\.?|inr|₹)\s*(\d+(?:\.\d+)?)', caseSensitive: false),
    RegExp(r'(\d+(?:\.\d+)?)\s*(?:rs\.?|inr)', caseSensitive: false),
  ];

  for (final re in patterns) {
    final m = re.firstMatch(normalized);
    if (m != null) {
      final v = double.tryParse(m.group(1)!);
      if (v != null) return v;
    }
  }

  return null;
}

/// Extract card/account reference and type (card vs account)
({String ref, bool isCard}) _extractAccountRefAndType(String body) {
  final text = body.toLowerCase();

  /// 1️⃣ A/c patterns → account
  final accountMatch = RegExp(
    r'(?:a/c|account)\s*(?:no\.?|number)?\s*([x\*]*\d{4,})',
  ).firstMatch(text);

  if (accountMatch != null) {
    final digits = accountMatch.group(1)!.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.length >= 4) {
      return (ref: '****${digits.substring(digits.length - 4)}', isCard: false);
    }
  }

  /// 2️⃣ Card patterns → card
  final cardMatch = RegExp(
    r'card\s*(?:no\.?|number)?\s*([x\*]*\d{4,})',
  ).firstMatch(text);

  if (cardMatch != null) {
    final digits = cardMatch.group(1)!.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.length >= 4) {
      return (ref: '****${digits.substring(digits.length - 4)}', isCard: true);
    }
  }

  /// 3️⃣ ending 1234 → typically card
  final endingMatch = RegExp(
    r'(?:ending|ends|last)\s*(?:with)?\s*(\d{4})',
  ).firstMatch(text);

  if (endingMatch != null) {
    return (ref: '****${endingMatch.group(1)}', isCard: true);
  }

  /// 4️⃣ fallback masked number
  final fallback = RegExp(
    r'([x\*]{2,}\d{4,})',
  ).allMatches(text);

  for (final m in fallback) {
    final snippetStart = (m.start - 15).clamp(0, text.length);
    final context = text.substring(snippetStart, m.start);

    if (context.contains('block') ||
        context.contains('otp') ||
        context.contains('ref')) {
      continue;
    }

    final digits = m.group(1)!.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.length >= 4) {
      return (ref: '****${digits.substring(digits.length - 4)}', isCard: false);
    }
  }

  return (ref: 'Unknown', isCard: false);
}

/// Merchant extraction
String? _extractMerchant(String body) {
  final patterns = [
    RegExp(r'at\s+([A-Za-z0-9\.\- ]{2,30})', caseSensitive: false),
    RegExp(r'on\s+([A-Za-z0-9\.\- ]{2,30})', caseSensitive: false),
  ];

  for (final p in patterns) {
    final m = p.firstMatch(body);
    if (m != null) {
      return m.group(1)?.trim();
    }
  }

  return null;
}

/// Debit entry model
class DebitEntry {
  DebitEntry({
    required this.bankName,
    required this.accountRef,
    required this.isCard,
    required this.date,
    this.amount,
    this.merchant,
    required this.body,
  });

  final String bankName;
  final String accountRef;
  final bool isCard;
  final DateTime date;
  final double? amount;
  final String? merchant;
  final String body;
}

void main() {
  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  ThemeMode _themeMode = ThemeMode.dark;

  void _setThemeMode(ThemeMode mode) {
    setState(() => _themeMode = mode);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SMS Finance Parser',
      theme: ThemeData(useMaterial3: true),
      darkTheme: ThemeData.dark(useMaterial3: true),
      themeMode: _themeMode,
      home: SmsReaderPage(
        themeMode: _themeMode,
        onThemeModeChanged: _setThemeMode,
      ),
    );
  }
}

class SmsReaderPage extends StatefulWidget {
  const SmsReaderPage({
    super.key,
    required this.themeMode,
    required this.onThemeModeChanged,
  });

  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;

  @override
  State<SmsReaderPage> createState() => _SmsReaderPageState();
}

class _SmsReaderPageState extends State<SmsReaderPage> {
  List<SmsMessage> _inboxSms = [];
  bool _loading = false;

  /// Selected month for filtering (default: current month)
  late DateTime _selectedMonth;

  static const List<String> _monthNames = [
    'January', 'February', 'March', 'April', 'May', 'June',
    'July', 'August', 'September', 'October', 'November', 'December',
  ];

  @override
  void initState() {
    super.initState();
    _selectedMonth = DateTime(DateTime.now().year, DateTime.now().month);
    if (Platform.isAndroid) {
      _loadSms();
    }
  }

  Future<void> _loadSms() async {
    setState(() => _loading = true);

    final status = await Permission.sms.request();

    if (!status.isGranted) {
      setState(() => _loading = false);
      return;
    }

    final telephony = Telephony.instance;

    final inbox = await telephony.getInboxSms(
      sortOrder: [OrderBy(SmsColumn.DATE, sort: Sort.DESC)],
    );

    setState(() {
      _inboxSms = inbox;
      _loading = false;
    });
  }

  /// Filter bank debit SMS
  List<SmsMessage> get _bankDebits {
    return _inboxSms.where(_isDebitMessage).toList();
  }

  /// Parse debit entries
  List<DebitEntry> get _bankEntries {
    final list = <DebitEntry>[];

    for (final sms in _bankDebits) {
      final body = sms.body ?? '';
      final refAndType = _extractAccountRefAndType(body);

      list.add(
        DebitEntry(
          bankName: _inferBankName(sms.address ?? '', body),
          accountRef: refAndType.ref,
          isCard: refAndType.isCard,
          amount: _parseAmount(body),
          merchant: _extractMerchant(body),
          date: DateTime.fromMillisecondsSinceEpoch(sms.date ?? 0),
          body: body,
        ),
      );
    }

    return list;
  }

  /// Group by bank + account, filtered to selected month only
  Map<String, List<DebitEntry>> get _groupedBySelectedMonth {
    final y = _selectedMonth.year;
    final m = _selectedMonth.month;
    final map = <String, List<DebitEntry>>{};

    for (final e in _bankEntries) {
      if (e.date.year != y || e.date.month != m) continue;
      final key = '${e.bankName} ${e.accountRef}';
      map.putIfAbsent(key, () => []).add(e);
    }

    return map;
  }

  Future<void> _pickMonth() async {
    final now = DateTime.now();
    final initialYear = _selectedMonth.year;
    final initialMonth = _selectedMonth.month;

    final picked = await showModalBottomSheet<DateTime>(
      context: context,
      isScrollControlled: true,
      builder: (context) => _MonthPickerSheet(
        initialYear: initialYear,
        initialMonth: initialMonth,
        firstYear: 2020,
        lastYear: now.year,
        lastMonth: now.month,
        monthNames: _monthNames,
      ),
    );
    if (picked != null && mounted) {
      setState(() {
        _selectedMonth = picked;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final grouped = _groupedBySelectedMonth;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Bank Transactions'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _loadSms,
          ),
        ],
      ),
      drawer: Drawer(
        child: Column(
          children: [
            Expanded(
              child: ListView(
                padding: EdgeInsets.zero,
                children: [
                  DrawerHeader(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          Theme.of(context).colorScheme.primary,
                          Theme.of(context).colorScheme.primaryContainer,
                        ],
                      ),
                    ),
                    child: SafeArea(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: Theme.of(context).colorScheme.onPrimary.withOpacity(0.2),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Icon(
                              Icons.account_balance_wallet_rounded,
                              size: 32,
                              color: Theme.of(context).colorScheme.onPrimary,
                            ),
                          ),
                          const SizedBox(height: 16),
                          Text(
                            'Track Every Rupee',
                            style: Theme.of(context).textTheme.titleLarge?.copyWith(
                                  color: Theme.of(context).colorScheme.onPrimary,
                                  fontWeight: FontWeight.bold,
                                  letterSpacing: 0.5,
                                ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Your spends, one place',
                            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                  color: Theme.of(context).colorScheme.onPrimary.withOpacity(0.9),
                                ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  ListTile(
                    leading: const Icon(Icons.summarize),
                    title: const Text('SMS'),
                    onTap: () {
                      Navigator.pop(context);
                    },
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: Icon(
                widget.themeMode == ThemeMode.dark
                    ? Icons.dark_mode_rounded
                    : Icons.light_mode_rounded,
              ),
              title: const Text('Theme'),
              subtitle: Text(
                widget.themeMode == ThemeMode.dark ? 'Dark' : 'Light',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              trailing: Switch(
                value: widget.themeMode == ThemeMode.dark,
                onChanged: (isDark) {
                  widget.onThemeModeChanged(
                    isDark ? ThemeMode.dark : ThemeMode.light,
                  );
                },
              ),
            ),
          ],
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Material(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  child: InkWell(
                    onTap: _pickMonth,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                      child: Row(
                        children: [
                          const Icon(Icons.calendar_month),
                          const SizedBox(width: 12),
                          Text(
                            '${_monthNames[_selectedMonth.month - 1]} ${_selectedMonth.year}',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          const Spacer(),
                          const Icon(Icons.arrow_drop_down),
                        ],
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: _SummaryView(
                    grouped: grouped,
                    onAccountTap: (accountKey, transactions) {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (context) => AccountTransactionsPage(
                            accountKey: accountKey,
                            transactions: transactions,
                            monthLabel: '${_monthNames[_selectedMonth.month - 1]} ${_selectedMonth.year}',
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
    );
  }
}

/// Month-only picker sheet (no date selection).
class _MonthPickerSheet extends StatefulWidget {
  const _MonthPickerSheet({
    required this.initialYear,
    required this.initialMonth,
    required this.firstYear,
    required this.lastYear,
    required this.lastMonth,
    required this.monthNames,
  });

  final int initialYear;
  final int initialMonth;
  final int firstYear;
  final int lastYear;
  final int lastMonth;
  final List<String> monthNames;

  @override
  State<_MonthPickerSheet> createState() => _MonthPickerSheetState();
}

class _MonthPickerSheetState extends State<_MonthPickerSheet> {
  late int _year;

  @override
  void initState() {
    super.initState();
    _year = widget.initialYear;
  }

  bool _isMonthEnabled(int month) {
    if (_year < widget.firstYear || _year > widget.lastYear) return false;
    if (_year == widget.lastYear && month > widget.lastMonth) return false;
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final years = List.generate(
      widget.lastYear - widget.firstYear + 1,
      (i) => widget.firstYear + i,
    ).reversed.toList();

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Select month',
              style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
            ),
            const SizedBox(height: 20),
            DropdownButtonFormField<int>(
              value: _year,
              decoration: const InputDecoration(
                labelText: 'Year',
                border: OutlineInputBorder(),
              ),
              items: years.map((y) => DropdownMenuItem(value: y, child: Text('$y'))).toList(),
              onChanged: (y) {
                if (y != null) setState(() => _year = y);
              },
            ),
            const SizedBox(height: 16),
            Text(
              'Month',
              style: theme.textTheme.labelLarge,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: List.generate(12, (index) {
                final month = index + 1;
                final enabled = _isMonthEnabled(month);
                final isSelected = _year == widget.initialYear && month == widget.initialMonth;
                return Material(
                  color: isSelected
                      ? theme.colorScheme.primaryContainer
                      : (enabled ? theme.colorScheme.surfaceContainerHighest : theme.colorScheme.surfaceContainerLow),
                  borderRadius: BorderRadius.circular(8),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: enabled
                        ? () => Navigator.of(context).pop(DateTime(_year, month))
                        : null,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      child: Text(
                        widget.monthNames[index],
                        style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: isSelected ? FontWeight.w600 : null,
                              color: enabled
                                  ? (isSelected ? theme.colorScheme.onPrimaryContainer : theme.colorScheme.onSurface)
                                  : theme.colorScheme.onSurface.withOpacity(0.4),
                            ),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ],
        ),
      ),
    );
  }
}

/// Summary view: accounts only (no transactions). Tap account → transactions page.
class _SummaryView extends StatelessWidget {
  const _SummaryView({
    required this.grouped,
    required this.onAccountTap,
  });

  final Map<String, List<DebitEntry>> grouped;
  final void Function(String accountKey, List<DebitEntry> transactions) onAccountTap;

  @override
  Widget build(BuildContext context) {
    if (grouped.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.inbox_outlined, size: 64, color: Theme.of(context).colorScheme.outline),
              const SizedBox(height: 16),
              Text(
                'No transactions this month',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Text(
                'Change the month above or use an account in this month to see it here.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context).colorScheme.onSurface.withOpacity(0.7),
                    ),
              ),
            ],
          ),
        ),
      );
    }
    return ListView.builder(
      itemCount: grouped.length,
      itemBuilder: (context, index) {
        final entry = grouped.entries.elementAt(index);
        final accountKey = entry.key;
        final transactions = entry.value;
        final isCard = transactions.isNotEmpty && transactions.first.isCard;
        final total = transactions.fold<double>(
          0,
          (sum, t) => sum + (t.amount ?? 0),
        );

        return Card(
          margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            leading: CircleAvatar(
              child: Icon(isCard ? Icons.credit_card : Icons.account_balance),
            ),
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(accountKey),
                const SizedBox(height: 4),
                Chip(
                  avatar: Icon(
                    isCard ? Icons.credit_card : Icons.account_balance_wallet,
                    size: 16,
                    color: isCard ? Colors.deepPurple : Colors.teal,
                  ),
                  label: Text(
                    isCard ? 'Card' : 'Account',
                    style: const TextStyle(fontSize: 12),
                  ),
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            subtitle: Text(
              'Total ₹${total.toStringAsFixed(2)} • ${transactions.length} txns',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => onAccountTap(accountKey, transactions),
          ),
        );
      },
    );
  }
}

/// Account transactions page with lazy-loaded list.
class AccountTransactionsPage extends StatelessWidget {
  const AccountTransactionsPage({
    super.key,
    required this.accountKey,
    required this.transactions,
    this.monthLabel,
  });

  final String accountKey;
  final List<DebitEntry> transactions;
  final String? monthLabel;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: monthLabel != null
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    accountKey,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 18),
                  ),
                  Text(
                    monthLabel!,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurface.withOpacity(0.8),
                        ) ?? const TextStyle(fontSize: 12),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              )
            : Text(
                accountKey,
                overflow: TextOverflow.ellipsis,
              ),
      ),
      body: ListView.builder(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        itemCount: transactions.length,
        itemBuilder: (context, index) {
          final t = transactions[index];
          final dateStr = _formatDate(t.date);
          return Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Material(
              color: Theme.of(context).colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(12),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => _showFullMessage(context, t, dateStr),
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: Theme.of(context).colorScheme.errorContainer,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          Icons.arrow_upward_rounded,
                          color: Theme.of(context).colorScheme.onErrorContainer,
                          size: 24,
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  Icons.schedule_rounded,
                                  size: 14,
                                  color: Theme.of(context).colorScheme.primary,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  dateStr,
                                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                                        color: Theme.of(context).colorScheme.primary,
                                        fontWeight: FontWeight.w600,
                                      ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              t.amount != null
                                  ? '₹${t.amount!.toStringAsFixed(2)}'
                                  : 'Amount unknown',
                              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.bold,
                                  ),
                            ),
                            if (t.merchant != null) ...[
                              const SizedBox(height: 4),
                              Text(
                                t.merchant!,
                                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                                    ),
                                overflow: TextOverflow.ellipsis,
                                maxLines: 1,
                              ),
                            ],
                            const SizedBox(height: 6),
                            Text(
                              t.body,
                              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                    color: Theme.of(context).colorScheme.onSurface.withOpacity(0.75),
                                    height: 1.3,
                                  ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                Icon(
                                  Icons.touch_app_rounded,
                                  size: 12,
                                  color: Theme.of(context).colorScheme.outline,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  'Tap for full message',
                                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                        color: Theme.of(context).colorScheme.outline,
                                      ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        color: Theme.of(context).colorScheme.outline,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  static String _formatDate(DateTime d) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    final h = d.hour;
    final m = d.minute;
    final hour12 = h == 0 ? 12 : (h > 12 ? h - 12 : h);
    final period = h < 12 ? 'AM' : 'PM';
    final timeStr = '$hour12:${m.toString().padLeft(2, '0')} $period';
    return '${d.day} ${months[d.month - 1]} ${d.year}, $timeStr';
  }

  static void _showFullMessage(BuildContext context, DebitEntry t, String dateStr) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (context) => DraggableScrollableSheet(
        initialChildSize: 0.65,
        minChildSize: 0.4,
        maxChildSize: 0.92,
        expand: false,
        builder: (context, scrollController) => Container(
          decoration: BoxDecoration(
            color: colorScheme.surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.1),
                blurRadius: 12,
                offset: const Offset(0, -4),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 12),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: colorScheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 20),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: colorScheme.errorContainer,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Icon(
                        Icons.receipt_long_rounded,
                        color: colorScheme.onErrorContainer,
                        size: 28,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Transaction details',
                            style: theme.textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.bold,
                                ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            dateStr,
                            style: theme.textTheme.bodySmall?.copyWith(
                                  color: colorScheme.primary,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
              Flexible(
                child: ListView(
                  controller: scrollController,
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
                  children: [
                    _DetailChip(
                      label: 'Amount',
                      value: t.amount != null
                          ? '₹${t.amount!.toStringAsFixed(2)}'
                          : 'Unknown',
                      valueStyle: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.bold,
                            color: colorScheme.error,
                          ),
                    ),
                    if (t.merchant != null) ...[
                      const SizedBox(height: 12),
                      _DetailChip(
                        label: 'Merchant',
                        value: t.merchant!,
                      ),
                    ],
                    const SizedBox(height: 20),
                    Text(
                      'Full message',
                      style: theme.textTheme.labelLarge?.copyWith(
                            color: colorScheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: colorScheme.surfaceContainerHighest.withOpacity(0.5),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: colorScheme.outlineVariant.withOpacity(0.5),
                        ),
                      ),
                      child: SelectableText(
                        t.body,
                        style: theme.textTheme.bodyLarge?.copyWith(
                              height: 1.5,
                              letterSpacing: 0.2,
                            ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DetailChip extends StatelessWidget {
  const _DetailChip({
    required this.label,
    required this.value,
    this.valueStyle,
  });

  final String label;
  final String value;
  final TextStyle? valueStyle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
          ),
          Flexible(
            child: Text(
              value,
              style: (valueStyle ?? theme.textTheme.bodyMedium)?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
              textAlign: TextAlign.end,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}