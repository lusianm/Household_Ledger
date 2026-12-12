import 'dart:convert';

import '../data/ledger_store.dart';
import 'recurrence.dart';
import 'value.dart';

class LedgerService {
  final LedgerStore store;
  LedgerService(this.store);
  void checkAccount(String id) =>
      require(store.get('account', id) != null, '계좌를 먼저 등록해 주세요.');
  void checkDate(String value) {
    date(value);
    require(value.compareTo(today()) <= 0, '미래 내역은 정기 내역으로 등록해 주세요.');
  }

  void seedCategories() {
    final initializedTypes = store.events
        .where((e) => e['kind'] == 'category')
        .map((e) => e['data']['type'])
        .toSet();
    final changes = <(String, Json)>[];
    for (final group in defaults.entries) {
      if (initializedTypes.contains(group.key)) continue;
      // Existing ledgers only receive the newly supported transfer defaults.
      if (initializedTypes.isNotEmpty && group.key != 'transfer') continue;
      for (final parent in group.value.entries) {
        final id = stableId('${store.ledgerId}/${group.key}/${parent.key}');
        changes.add((
          'category',
          {'id': id, 'type': group.key, 'name': parent.key, 'parent': null},
        ));
        for (final name in parent.value) {
          changes.add((
            'category',
            {
              'id': stableId('$id/$name'),
              'type': group.key,
              'name': name,
              'parent': id,
            },
          ));
        }
      }
    }
    if (changes.isNotEmpty) store.saveBatch(changes);
  }

  String saveAccount({
    String? id,
    required String name,
    String kind = 'bank',
    int opening = 0,
    bool liquid = true,
    String? opened,
  }) {
    final key = id ?? uuid.v4();
    final old = store.get('account', key);
    require(
      !store
          .all('account')
          .any((a) => a['id'] != key && a['name'] == name.trim()),
      '같은 이름의 계좌가 있어요. 구분할 수 있는 이름을 입력해 주세요.',
    );
    store.save('account', {
      ...?old,
      'id': key,
      'name': name.trim(),
      'kind': kind,
      'liquid': kind != 'card' && liquid,
      'opening': old?['opening'] ?? opening,
      'date': old?['date'] ?? opened ?? today(),
    });
    return key;
  }

  void saveCategory(String type, String name, {String? parent, String? id}) {
    final label = name.trim();
    require(label.isNotEmpty && label.length <= 60, '분류 이름은 1~60자로 입력해 주세요.');
    if (parent != null) {
      final p = store.get('category', parent);
      require(
        p != null &&
            p['deleted'] != true &&
            p['parent'] == null &&
            p['type'] == type,
        '대분류를 선택해 주세요.',
      );
    }
    require(
      !store
          .all('category')
          .any(
            (c) =>
                c['type'] == type &&
                c['parent'] == parent &&
                c['name'] == label &&
                c['id'] != id,
          ),
      '같은 이름의 분류가 있어요.',
    );
    store.save('category', {
      'id': id ?? uuid.v4(),
      'name': label,
      'type': type,
      'parent': parent,
    });
  }

  void deleteCategory(String id) {
    final targets = store
        .all('category')
        .where((c) => c['id'] == id || c['parent'] == id);
    store.saveBatch(
      targets.map((c) => ('category', {...c, 'deleted': true})).toList(),
    );
  }

  Json allocation(
    int amount,
    String category, {
    String? subcategory,
    String? categoryId,
    String? subcategoryId,
  }) => {
    'amount': amount,
    'category_name': category,
    'subcategory_name': subcategory?.isEmpty == true ? null : subcategory,
    'category_id': categoryId,
    'subcategory_id': subcategoryId,
  };
  Json makeEntry({
    String? id,
    required String type,
    required int amount,
    required String account,
    String? destination,
    required String on,
    String? time,
    String memo = '',
    List<Json> allocations = const [],
    List<Json> shares = const [],
  }) {
    checkAccount(account);
    checkDate(on);
    if (type == 'transfer') {
      require(
        destination != null && destination != account,
        '서로 다른 출발·도착 계좌를 선택해 주세요.',
      );
      checkAccount(destination!);
    }
    return {
      'id': id ?? uuid.v4(),
      'date': on,
      'time': ?time,
      'type': type,
      'amount': amount,
      'memo': memo,
      'postings': [
        {'account': account, 'delta': type == 'income' ? amount : -amount},
        if (type == 'transfer') {'account': destination, 'delta': amount},
      ],
      'allocations': allocations,
      'shares': shares,
      'receipts': <Json>[],
      'refunds': <Json>[],
    };
  }

  void saveEntry(Json entry) {
    checkDate(entry['date'] as String);
    for (final p in rows(entry['postings'])) {
      checkAccount(p['account'] as String);
    }
    store.save('entry', entry);
  }

  int remainingShare(Json entry, Json share) =>
      (share['amount'] as int) -
      sumMoney(
        rows(entry['receipts'])
            .where((r) => r['voided'] != true && r['share'] == share['id'])
            .map((r) => r['amount'] as int),
      );
  void receive(
    String entryId,
    String shareId,
    int amount,
    String account,
    String on,
  ) {
    checkAccount(account);
    checkDate(on);
    final entry = store.get('entry', entryId)!;
    require(entry['deleted'] != true, '삭제된 정산입니다.');
    entry['receipts'] = [
      ...rows(entry['receipts']),
      {
        'id': uuid.v4(),
        'share': shareId,
        'amount': amount,
        'account': account,
        'date': on,
      },
    ];
    store.save('entry', entry);
  }

  void waive(String entryId, String shareId) {
    final e = store.get('entry', entryId)!;
    final shares = rows(e['shares']);
    final share = shares.firstWhere((s) => s['id'] == shareId);
    final left = remainingShare(e, share);
    require(left > 0, '남은 정산금이 없어요.');
    final allocations = rows(e['allocations']);
    require(allocations.isNotEmpty, '본인 부담 분류를 먼저 지정해 주세요.');
    allocations.first['amount'] = (allocations.first['amount'] as int) + left;
    share['amount'] = (share['amount'] as int) - left;
    e['shares'] = shares.where((s) => s['amount'] > 0).toList();
    e['allocations'] = allocations;
    store.save('entry', e);
  }

  void voidChild(String kind, String ownerId, String field, String childId) {
    final parent = store.get(kind, ownerId)!;
    final list = rows(parent[field]);
    list.firstWhere((e) => e['id'] == childId)['voided'] = true;
    parent[field] = list;
    store.save(kind, parent);
  }

  void refund(String id, int amount, String account, String on) {
    positiveMoney(amount);
    checkAccount(account);
    checkDate(on);
    final e = store.get('entry', id)!;
    require(
      e['type'] == 'expense' && rows(e['shares']).isEmpty,
      '공동 결제는 정산을 정리한 뒤 환불을 기록해 주세요.',
    );
    final source = rows(e['allocations']);
    final prior = rows(e['refunds']).where((r) => r['voided'] != true);
    final remaining = [
      for (var i = 0; i < source.length; i++)
        (source[i]['amount'] as int) +
            sumMoney(
              prior.map((r) => rows(r['allocations'])[i]['amount'] as int),
            ),
    ];
    final total = sumMoney(remaining);
    require(amount <= total, '남은 환불 가능액을 초과해요.');
    final amounts = remaining.map((n) => n * amount ~/ total).toList();
    var remainder = amount - sumMoney(amounts);
    for (var i = 0; i < amounts.length && remainder > 0; i++) {
      if (amounts[i] < remaining[i]) {
        amounts[i]++;
        remainder--;
      }
    }
    e['refunds'] = [
      ...rows(e['refunds']),
      {
        'id': uuid.v4(),
        'amount': amount,
        'account': account,
        'date': on,
        'allocations': [
          for (var i = 0; i < source.length; i++)
            {...source[i], 'amount': -amounts[i]},
        ],
      },
    ];
    store.save('entry', e);
  }

  String createDebt({
    required String person,
    required String direction,
    required int amount,
    required String on,
    String? account,
    String? due,
    String memo = '',
  }) {
    checkDate(on);
    if (account != null) checkAccount(account);
    final id = uuid.v4();
    store.save('debt', {
      'id': id,
      'person': person.trim(),
      'direction': direction,
      'date': on,
      'due': due,
      'memo': memo,
      'events': [
        {
          'id': uuid.v4(),
          'type': 'add',
          'amount': amount,
          'date': on,
          'account': account,
        },
      ],
    });
    return id;
  }

  int debtBalance(Json debt) => sumMoney(
    rows(debt['events'])
        .where((e) => e['voided'] != true)
        .map((e) => (e['amount'] as int) * (e['type'] == 'repay' ? -1 : 1)),
  );
  void debtEvent(
    String id,
    int amount,
    String on, {
    String type = 'repay',
    String? account,
  }) {
    checkDate(on);
    if (account != null) checkAccount(account);
    final d = store.get('debt', id)!;
    d['events'] = [
      ...rows(d['events']),
      {
        'id': uuid.v4(),
        'type': type,
        'amount': amount,
        'date': on,
        'account': account,
      },
    ];
    store.save('debt', d);
  }

  bool countsAsFixedExpense(Json revision) {
    if (revision['type'] == 'expense') return true;
    if (revision['type'] != 'transfer') return false;
    final included = revision['include_in_fixed_expenses'] as bool?;
    final destination = revision['destination'] as String?;
    return included ??
        (destination != null &&
            store.get('account', destination)?['kind'] == 'savings');
  }

  String saveRule(Json revision, {String? ruleId}) {
    checkAccount(revision['account'] as String);
    if (revision['type'] == 'transfer') {
      checkAccount(revision['destination'] as String);
    }
    final id = ruleId ?? uuid.v4();
    final rule =
        store.get('rule', id) ??
        {'id': id, 'paused': false, 'pauses': <Json>[], 'revisions': <Json>[]};
    revision = {
      ...revision,
      if (revision['type'] == 'transfer')
        'include_in_fixed_expenses': countsAsFixedExpense(revision),
      'id': uuid.v4(),
    };
    final revisions = rows(rule['revisions']);
    require(
      revisions.isEmpty ||
          (revision['effective'] as String).compareTo(
                revisions.last['effective'] as String,
              ) >=
              0,
      '변경 적용일은 이전 적용일과 같거나 뒤여야 해요.',
    );
    rule['revisions'] = [...revisions, revision];
    store.save('rule', rule);
    return id;
  }

  void toggleRule(String id) {
    final r = store.get('rule', id)!;
    if (r['ended_on'] != null) return;
    if (r['paused'] == true) {
      final until = day(date(today()).subtract(const Duration(days: 1)));
      r['pauses'] = [
        ...rows(r['pauses']),
        if ((r['paused_from'] as String).compareTo(until) <= 0)
          {'from': r['paused_from'], 'until': until},
      ];
      r['paused'] = false;
    } else {
      r['paused'] = true;
      r['paused_from'] = today();
    }
    store.save('rule', r);
  }

  void endRule(String id) {
    final rule = store.get('rule', id)!;
    if (rule['ended_on'] == null) {
      store.save('rule', {...rule, 'ended_on': today()});
    }
  }

  List<(Json, String)> dueDates(Json rule, String until, {String? from}) {
    final revisions = rows(rule['revisions']);
    final result = <(Json, String)>[];
    if (rule['deleted'] == true) return result;
    for (var i = 0; i < revisions.length; i++) {
      final r = revisions[i];
      final first = [r['start'] as String, r['effective'] as String, ?from]
        ..sort();
      final end = [until, ?r['end'] as String?]..sort();
      for (final on in recurrenceDates(r, first.last, end.first)) {
        if ((i + 1 < revisions.length &&
                on.compareTo(revisions[i + 1]['effective'] as String) >= 0) ||
            (rule['ended_on'] != null &&
                on.compareTo(rule['ended_on'] as String) >= 0)) {
          break;
        }
        final paused =
            rule['paused'] == true &&
                on.compareTo(rule['paused_from'] as String) >= 0 ||
            rows(rule['pauses']).any(
              (p) =>
                  on.compareTo(p['from'] as String) >= 0 &&
                  on.compareTo(p['until'] as String) <= 0,
            );
        if (!paused) result.add((r, on));
      }
    }
    return result;
  }

  Map<String, Json> _recordedOccurrences(String from, String until) => {
    for (final row in store.query(
      'SELECT rule_id, scheduled_on, transaction_id, status FROM recurring_occurrences WHERE scheduled_on BETWEEN ? AND ?',
      [from, until],
    ))
      occurrenceKey(row['rule_id'] as String, row['scheduled_on'] as String):
          row,
  };

  List<RecurringOccurrence> availableOccurrences({
    required String type,
    required String account,
    required String on,
    String? destination,
    String? entryId,
  }) {
    final center = date(on);
    final from = day(center.subtract(const Duration(days: 45)));
    final until = day(center.add(const Duration(days: 45)));
    final recorded = _recordedOccurrences(from, until);
    final result = <RecurringOccurrence>[];
    for (final rule in store.all('rule')) {
      final ruleId = rule['id'] as String;
      if (store.conflicts.containsKey('rule/$ruleId')) continue;
      for (final (revision, scheduled) in dueDates(rule, until, from: from)) {
        final row = recorded[occurrenceKey(ruleId, scheduled)];
        if (revision['type'] == type &&
            revision['account'] == account &&
            (type != 'transfer' || revision['destination'] == destination) &&
            (row == null ||
                row['transaction_id'] != null &&
                    row['transaction_id'] == entryId)) {
          result.add((ruleId: ruleId, revision: revision, on: scheduled));
        }
      }
    }
    result.sort((a, b) {
      final distance = date(a.on)
          .difference(center)
          .inDays
          .abs()
          .compareTo(date(b.on).difference(center).inDays.abs());
      if (distance != 0) return distance;
      final byDate = a.on.compareTo(b.on);
      return byDate == 0 ? a.ruleId.compareTo(b.ruleId) : byDate;
    });
    return result;
  }

  void linkOccurrence(Json entry, String ruleId, String on) {
    final existing = store.get('entry', entry['id'] as String);
    if (existing?['rule'] == ruleId &&
        (existing?['scheduled_on'] ?? existing?['date']) == on) {
      for (final key in [
        'rule',
        'rule_revision',
        'scheduled_on',
        'occurrence_linked',
      ]) {
        if (existing!.containsKey(key)) entry[key] = existing[key];
      }
      return;
    }
    final rule = store.get('rule', ruleId);
    require(
      rule != null && !store.conflicts.containsKey('rule/$ruleId'),
      '정기 일정을 다시 선택해 주세요.',
    );
    final revision = dueDates(rule!, on, from: on).firstOrNull?.$1;
    require(revision != null, '예정된 회차를 다시 선택해 주세요.');
    final posts = rows(entry['postings']);
    require(
      revision!['type'] == entry['type'] &&
          revision['account'] == posts.first['account'] &&
          (entry['type'] != 'transfer' ||
              revision['destination'] == posts.last['account']),
      '거래 유형과 계좌가 같은 정기 회차를 선택해 주세요.',
    );
    final recorded = _recordedOccurrences(on, on)[occurrenceKey(ruleId, on)];
    require(recorded == null, '이미 처리된 정기 회차입니다. 다른 회차를 선택해 주세요.');
    entry.addAll({
      'rule': ruleId,
      'rule_revision': revision['id'],
      'scheduled_on': on,
      'occurrence_linked': true,
    });
  }

  List<Json> recurringItems(String period, {String? asOf}) {
    final from = periodStart(period);
    final until = periodEnd(period);
    final forecastFrom = periodStart(monthOf(asOf ?? today()));
    final recorded = _recordedOccurrences(from, until);
    final items = <Json>[];
    for (final row in recorded.values) {
      final id = row['transaction_id'] as String?;
      final entry = id == null ? null : store.get('entry', id);
      if (entry == null) continue;
      final rule = store.get('rule', row['rule_id'] as String);
      final revision = rows(
        rule?['revisions'],
      ).where((r) => r['id'] == entry['rule_revision']).firstOrNull;
      items.add({
        ...entry,
        'scheduled_on': row['scheduled_on'],
        'expected_amount': revision?['amount'],
        'actual': true,
      });
    }
    final first = from.compareTo(forecastFrom) < 0 ? forecastFrom : from;
    for (final rule in store.all('rule')) {
      final id = rule['id'] as String;
      if (store.conflicts.containsKey('rule/$id')) continue;
      for (final (revision, on) in dueDates(rule, until, from: first)) {
        if (recorded.containsKey(occurrenceKey(id, on))) continue;
        items.add({
          ...revision,
          'rule': id,
          'date': on,
          'scheduled_on': on,
          'actual': false,
        });
      }
    }
    return items;
  }

  /// Calendar-period totals, without counting generated or skipped occurrences twice.
  Map<String, int> plannedFlow(String period, {String? asOf}) {
    final cutoff = asOf ?? today();
    final from = periodStart(period);
    final end = periodEnd(period);
    final forecastFrom = periodStart(monthOf(cutoff));
    final known = _recordedOccurrences(from, end);
    final totals = <String, int>{
      for (final type in ['income', 'expense', 'transfer'])
        'scheduled_$type': 0,
      'future_income': 0,
      'future_expense': 0,
    };
    for (final rule in store.all('rule')) {
      if (store.conflicts.containsKey('rule/${rule['id']}')) continue;
      for (final (revision, on) in dueDates(rule, end, from: from)) {
        final type = revision['type'] as String;
        final amount = revision['amount'] as int;
        totals['scheduled_$type'] = totals['scheduled_$type']! + amount;
        if (on.compareTo(forecastFrom) >= 0 &&
            !known.containsKey(occurrenceKey(rule['id'] as String, on))) {
          if (type == 'income') {
            totals['future_income'] = totals['future_income']! + amount;
          }
          if (countsAsFixedExpense(revision)) {
            totals['future_expense'] = totals['future_expense']! + amount;
          }
        }
      }
    }
    // Transfers have no expense allocation. Use the linked transaction amount
    // and the rule revision for that occurrence, assigned to its scheduled period.
    var linkedFixedTransfers = 0;
    for (final row in store.query(
      '''
      SELECT t.amount, r.body
      FROM recurring_occurrences o
      JOIN transactions t ON t.id=o.transaction_id
      JOIN recurring_rule_revisions r ON r.id=o.rule_revision_id AND r.rule_id=o.rule_id
      WHERE t.type='transfer' AND o.scheduled_on BETWEEN ? AND ?
      ''',
      [from, end],
    )) {
      if (countsAsFixedExpense(jsonDecode(row['body'] as String) as Json)) {
        linkedFixedTransfers += row['amount'] as int;
      }
    }
    for (final type in ['income', 'expense']) {
      final actual = store.flow(period, type);
      final regular = store.query('''
        WITH linked_amounts AS (
          SELECT a.amount, t.date posted_on,
            CASE WHEN t.type='refund' THEN t.date ELSE o.scheduled_on END assigned_on
          FROM transaction_allocations a
          JOIN transactions t ON t.id=a.transaction_id
          JOIN recurring_occurrences o
            ON o.transaction_id=CASE WHEN t.type='refund' THEN t.owner_id ELSE t.id END
          WHERE t.id NOT IN (SELECT transaction_id FROM settlement_members)
            AND ${type == 'income' ? "t.type='income'" : "t.type IN ('expense','refund')"}
            AND (t.date LIKE ? OR o.scheduled_on LIKE ?)
        )
        SELECT
          COALESCE(SUM(CASE WHEN posted_on LIKE ? THEN amount END),0) posted,
          COALESCE(SUM(CASE WHEN assigned_on LIKE ? THEN amount END),0) assigned
        FROM linked_amounts
        ''', List.filled(4, '$period%')).single;
      final assigned =
          (regular['assigned'] as int) +
          (type == 'expense' ? linkedFixedTransfers : 0);
      totals['actual_$type'] = actual;
      totals['actual_regular_$type'] = assigned;
      totals['expected_regular_$type'] = assigned + totals['future_$type']!;
      totals['expected_$type'] =
          actual -
          (regular['posted'] as int) +
          assigned +
          totals['future_$type']!;
    }
    totals['available'] =
        totals['expected_income']! - totals['expected_regular_expense']!;
    return totals;
  }

  (Json, String)? nextOccurrence(Json rule) {
    if (rule['paused'] == true || rule['ended_on'] != null) return null;
    final from = periodStart(monthOf(today()));
    final now = date(today());
    final last = rows(rule['revisions']).last;
    final mostRecentStart = date(last['start'] as String);
    final reference = mostRecentStart.isAfter(now) ? mostRecentStart : now;
    final interval = last['cycle'] == 'custom' ? last['interval'] as int : 1;
    final months = last['interval_unit'] == 'month' ? interval : 0;
    final days = last['interval_unit'] == 'week' ? 7 * interval : interval;
    final limit = DateTime.utc(
      reference.year + 2,
      reference.month + months,
      reference.day,
    ).add(Duration(days: months == 0 ? days : 0));
    final until = limit.year > 9999 ? '9999-12-31' : day(limit);
    final known = _recordedOccurrences(from, until);
    final ruleId = rule['id'] as String;
    return dueDates(
      rule,
      until,
      from: from,
    ).where((e) => !known.containsKey(occurrenceKey(ruleId, e.$2))).firstOrNull;
  }

  void skipOccurrence(Json rule, String on) {
    final ruleId = rule['id'] as String;
    final current = store.get('rule', ruleId);
    require(
      current != null && !store.conflicts.containsKey('rule/$ruleId'),
      '정기 일정을 다시 선택해 주세요.',
    );
    final matches = dueDates(current!, on, from: on);
    require(matches.isNotEmpty, '예정된 회차를 찾을 수 없어요.');
    final r = matches.single.$1;
    final id = stableId('${store.ledgerId}/occurrence/$ruleId/$on');
    require(
      _recordedOccurrences(on, on)[occurrenceKey(ruleId, on)] == null,
      '이미 처리된 정기 회차입니다.',
    );
    store.save('entry', {
      'id': id,
      'date': on,
      'type': r['type'],
      'amount': r['amount'],
      'memo': r['memo'] ?? '',
      'deleted': true,
      'rule': ruleId,
      'rule_revision': r['id'],
      'scheduled_on': on,
      'postings': [
        {
          'account': r['account'],
          'delta': r['type'] == 'income' ? r['amount'] : -(r['amount'] as int),
        },
        if (r['type'] == 'transfer')
          {'account': r['destination'], 'delta': r['amount']},
      ],
      'allocations':
          r['type'] == 'transfer' &&
              (r['category_name'] as String? ?? '').trim().isEmpty
          ? <Json>[]
          : [
              allocation(
                r['amount'] as int,
                r['category_name'] as String,
                subcategory: r['subcategory_name'] as String?,
                categoryId: r['category_id'] as String?,
                subcategoryId: r['subcategory_id'] as String?,
              ),
            ],
      'shares': <Json>[],
      'receipts': <Json>[],
      'refunds': <Json>[],
    });
  }
}

const defaults = {
  'transfer': {
    '저축': ['예금', '적금'],
  },
  'expense': {
    '식비': ['외식', '장보기', '카페'],
    '주거': ['월세', '관리비'],
    '쇼핑': ['의류', '생활용품'],
    '교통': ['대중교통', '택시'],
    '생활': ['통신', '생필품'],
    '여가': ['구독', '취미'],
    '의료': ['병원', '약'],
  },
  'income': {
    '급여': ['월급', '상여'],
    '부수입': ['용돈', '기타'],
    '금융': ['이자', '배당'],
  },
};
