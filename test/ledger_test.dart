import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:chagok/data/ledger_store.dart';
import 'package:chagok/data/interchange.dart';
import 'package:chagok/domain/ledger_service.dart';
import 'package:chagok/domain/value.dart';
import 'package:chagok/sync/drive_sync.dart';

void main() {
  late LedgerStore store;
  late LedgerService service;
  late String a, b;
  setUp(() {
    store = LedgerStore.memory();
    service = LedgerService(store);
    a = service.saveAccount(name: '생활비', opening: 1000000);
    b = service.saveAccount(name: '적금', kind: 'savings', liquid: false);
  });
  tearDown(() => store.close());
  Json expense({int amount = 90000, List<Json> shares = const []}) =>
      service.makeEntry(
        type: 'expense',
        amount: amount,
        account: a,
        on: '2026-01-12',
        memo: '모임',
        allocations: [
          service.allocation(
            amount - sumMoney(shares.map((s) => s['amount'] as int)),
            '식비',
            subcategory: '외식',
          ),
        ],
        shares: shares,
      );
  LedgerStore peer() {
    final p = LedgerStore.memory(ledger: store.ledgerId);
    p.merge(store.events);
    addTearDown(p.close);
    return p;
  }

  test('transfer changes both balances but never income or expense', () {
    service.saveEntry(
      service.makeEntry(
        type: 'transfer',
        amount: 500000,
        account: a,
        destination: b,
        on: '2026-01-10',
      ),
    );
    expect(store.balance(a), 500000);
    expect(store.balance(b), 500000);
    expect(store.flow('2026', 'expense'), 0);
    expect(store.flow('2026', 'income'), 0);
    expect(
      () => service.makeEntry(
        type: 'transfer',
        amount: 1,
        account: a,
        destination: a,
        on: '2026-01-10',
      ),
      throwsA(isA<LedgerException>()),
    );
  });
  test(
    'running balances include hidden history and recalculate after edits and sync',
    () {
      final bank = service.saveAccount(
        name: '잔액 통장',
        opening: 100000,
        opened: '2026-01-01',
      );
      final saving = service.saveAccount(
        name: '잔액 적금',
        opening: 5000,
        opened: '2026-01-01',
      );
      final first = service.makeEntry(
        id: 'z-first',
        type: 'expense',
        amount: 10000,
        account: bank,
        on: '2026-01-01',
        allocations: [service.allocation(10000, '식비')],
      );
      service.saveEntry(first);
      service.saveEntry(
        service.makeEntry(
          id: 'a-second',
          type: 'income',
          amount: 2000,
          account: bank,
          on: '2026-01-01',
          allocations: [service.allocation(2000, '이자')],
        ),
      );
      service.saveEntry(
        service.makeEntry(
          id: 'transfer-balance',
          type: 'transfer',
          amount: 20000,
          account: bank,
          destination: saving,
          on: '2026-02-01',
          memo: '찾을 이동',
        ),
      );
      int after(String id, String account) =>
          rows(
                store.entries().singleWhere((e) => e['id'] == id)['balances'],
              ).singleWhere((b) => b['account_id'] == account)['balance_after']
              as int;
      expect(after('opening:$bank', bank), 100000);
      expect(after('z-first', bank), 90000);
      expect(after('a-second', bank), 92000);
      expect(after('transfer-balance', bank), 72000);
      expect(after('transfer-balance', saving), 25000);
      final filtered = store
          .entries(period: '2026-02', account: saving, search: '찾을 이동')
          .single;
      expect(rows(filtered['balances']), [
        {'account_id': saving, 'delta': 20000, 'balance_after': 25000},
      ]);
      final other = peer();
      final edited = copyJson(first)..['amount'] = 15000;
      edited['postings'][0]['delta'] = -15000;
      edited['allocations'][0]['amount'] = 15000;
      service.saveEntry(edited);
      expect(after('transfer-balance', bank), 67000);
      store.remove('entry', 'a-second');
      expect(after('transfer-balance', bank), 65000);
      edited['date'] = '2026-03-01';
      service.saveEntry(edited);
      expect(after('transfer-balance', bank), 80000);
      other.merge(store.events.reversed.toList());
      expect(other.entries(account: bank), store.entries(account: bank));
      expect(after('z-first', bank), store.balance(bank));
    },
  );
  test('same-day times descend while running balances accumulate forward', () {
    final bank = service.saveAccount(
      name: '시간 통장',
      opening: 1000,
      opened: '2026-01-01',
    );
    for (final (id, on, memo, amount) in [
      ('a-early', '2026-01-01', '09:10 입금', 100),
      ('z-late', '2026-01-01', '21:30 입금', 200),
      ('y-seconds', '2026-01-01', '21:30:45 입금', 300),
      ('b-next', '2026-01-02', '00:01 입금', 400),
    ]) {
      service.saveEntry(
        service.makeEntry(
          id: id,
          type: 'income',
          amount: amount,
          account: bank,
          on: on,
          memo: memo,
          allocations: [service.allocation(amount, '기타')],
        ),
      );
    }
    final entries = store.entries(account: bank);
    expect(entries.map((e) => e['id']), [
      'b-next',
      'y-seconds',
      'z-late',
      'a-early',
      'opening:$bank',
    ]);
    expect(entries.map((e) => rows(e['balances']).single['balance_after']), [
      2000,
      1600,
      1300,
      1100,
      1000,
    ]);
    expect(
      rows(
        store.entries(account: bank, search: '09:10').single['balances'],
      ).single['balance_after'],
      1100,
    );
    final other = peer();
    expect(other.entries(account: bank), entries);
  });
  test(
    'explicit transaction times override legacy memo times and round-trip',
    () {
      final bank = service.saveAccount(
        name: '시간 통장',
        opening: 1000000,
        opened: '2025-12-31',
      );
      Json purchase(String time, String memo) => service.makeEntry(
        type: 'expense',
        amount: 90000,
        account: bank,
        on: '2026-01-12',
        time: time,
        memo: memo,
        allocations: [service.allocation(90000, '기타')],
      );
      final first = purchase('23:59', '07:00 구매');
      final second = purchase('00:00', '22:00 구매');
      service.saveEntry(first);
      service.saveEntry(second);
      var entries = store.entries(period: '2026-01', account: bank);
      expect(entries.map((e) => e['id']), [first['id'], second['id']]);
      expect(entries.map((e) => rows(e['balances']).single['balance_after']), [
        820000,
        910000,
      ]);
      expect(store.entries(search: '23:59').single['id'], first['id']);

      service.saveEntry({...first, 'time': ''});
      entries = store.entries(period: '2026-01', account: bank);
      expect(entries.map((e) => e['id']), [second['id'], first['id']]);
      expect(entries.map((e) => e['sort_time']), ['00:00:00', '']);
      expect(peer().entries(period: '2026-01', account: bank), entries);
      expect(
        () => service.saveEntry({...first, 'time': '24:00'}),
        throwsA(isA<LedgerException>()),
      );

      final interchange = Interchange(service);
      for (final (extension, bytes) in [
        ('csv', interchange.csvBytes()),
        ('xlsx', interchange.excelBytes()),
      ]) {
        final result = interchange.preview(bytes, extension);
        expect(result.map((row) => row.action), ['변경 없음', '변경 없음']);
        expect(
          {for (final row in result) row.entry!['id']: row.entry!['time']},
          {first['id']: '', second['id']: '00:00'},
        );
      }
    },
  );
  test(
    'running balances use actual cash for settlements refunds and debts',
    () {
      final bank = service.saveAccount(
        name: '공동 결제 통장',
        opening: 100000,
        opened: '2026-01-01',
      );
      final shared = service.makeEntry(
        type: 'expense',
        amount: 30000,
        account: bank,
        on: '2026-01-02',
        allocations: [service.allocation(10000, '식비')],
        shares: [
          {'id': 'balance-share', 'person': '친구', 'amount': 20000},
        ],
      );
      service.saveEntry(shared);
      service.receive(
        shared['id'] as String,
        'balance-share',
        20000,
        bank,
        '2026-01-03',
      );
      final ordinary = service.makeEntry(
        type: 'expense',
        amount: 5000,
        account: bank,
        on: '2026-01-04',
        allocations: [service.allocation(5000, '쇼핑')],
      );
      service.saveEntry(ordinary);
      service.refund(ordinary['id'] as String, 2000, bank, '2026-01-05');
      service.createDebt(
        person: '친구',
        direction: 'lent',
        amount: 10000,
        on: '2026-01-06',
        account: bank,
      );
      final entries = store.entries(account: bank);
      expect(
        entries
            .map((e) => rows(e['balances']).single['balance_after'])
            .toList(),
        [77000, 87000, 85000, 90000, 70000, 100000],
      );
      expect(store.flow('2026-01', 'expense'), 13000);
    },
  );
  test(
    'transfer categories survive sync and Excel without affecting flow',
    () async {
      service.saveCategory('transfer', '저축', id: 'saving-category');
      service.saveCategory(
        'transfer',
        '적금',
        parent: 'saving-category',
        id: 'deposit-category',
      );
      final entry = service.makeEntry(
        type: 'transfer',
        amount: 200000,
        account: a,
        destination: b,
        on: '2026-01-10',
        allocations: [
          service.allocation(
            200000,
            '저축',
            subcategory: '적금',
            categoryId: 'saving-category',
            subcategoryId: 'deposit-category',
          ),
        ],
      );
      service.saveEntry(entry);
      service.saveCategory('transfer', '저금', id: 'saving-category');
      service.deleteCategory('saving-category');
      final transport = MemoryTransport();
      await SyncEngine(store, transport).synchronize();
      final other = LedgerStore.memory(ledger: store.ledgerId);
      addTearDown(other.close);
      await SyncEngine(other, transport).synchronize();
      final allocation = other.allocations(entry['id'] as String).single;
      expect(allocation['category_name'], '저축');
      expect(allocation['subcategory_name'], '적금');
      expect(allocation['subcategory_id'], 'deposit-category');
      expect(other.balance(a), 800000);
      expect(other.balance(b), 200000);
      expect(other.flow('2026', 'income'), 0);
      expect(other.flow('2026', 'expense'), 0);
      final io = Interchange(service);
      expect(io.preview(io.excelBytes(), 'xlsx').single.action, '변경 없음');
      final csv = Uint8List.fromList(
        utf8.encode(
          '날짜,유형,금액,계좌,도착계좌,대분류,소분류,메모\r\n2026-01-02,이동,1234,생활비,적금,저축,예금,추가\r\n',
        ),
      );
      final imported = io.preview(csv, 'csv');
      expect(imported.single.error, isNull);
      io.apply(imported);
      expect(
        store
            .allocations(imported.single.entry!['id'] as String)
            .single['subcategory_name'],
        '예금',
      );
      final invalid = copyJson(entry);
      invalid['allocations'][0]['amount'] = 1;
      expect(() => service.saveEntry(invalid), throwsA(isA<LedgerException>()));
    },
  );
  test(
    'existing ledgers get transfer defaults once and preserve deletions',
    () {
      service.saveCategory('expense', '기존 분류');
      service.seedCategories();
      final parent = store
          .all('category')
          .singleWhere((c) => c['type'] == 'transfer' && c['parent'] == null);
      expect(parent['name'], '저축');
      expect(
        store
            .all('category')
            .where((c) => c['parent'] == parent['id'])
            .map((c) => c['name']),
        containsAll(['예금', '적금']),
      );
      service.deleteCategory(parent['id'] as String);
      final count = store.events.length;
      service.seedCategories();
      expect(store.events.length, count);
      expect(
        store.all('category').where((c) => c['type'] == 'transfer'),
        isEmpty,
      );
    },
  );
  test(
    'partial settlement keeps expense at own share and receipts out of income',
    () {
      final e = expense(
        shares: [
          {'id': 's1', 'person': '민수', 'amount': 30000},
          {'id': 's2', 'person': '지연', 'amount': 30000},
        ],
      );
      service.saveEntry(e);
      service.receive(e['id'] as String, 's1', 20000, a, '2026-02-01');
      expect(store.flow('2026-01', 'expense'), 30000);
      expect(store.flow('2026-02', 'income'), 0);
      expect(store.balance(a), 930000);
      final saved = store.get('entry', e['id'] as String)!;
      expect(service.remainingShare(saved, rows(saved['shares']).first), 10000);
      expect(
        () => service.receive(e['id'] as String, 's1', 20000, a, '2026-02-02'),
        throwsA(isA<LedgerException>()),
      );
      expect(store.balance(a), 930000);
      expect(
        () => store.remove('entry', e['id'] as String),
        throwsA(isA<LedgerException>()),
      );
    },
  );
  test('debt ledger without linked cash never changes assets', () {
    final id = service.createDebt(
      person: '현우',
      direction: 'lent',
      amount: 100000,
      on: '2026-01-01',
    );
    expect(store.balance(a), 1000000);
    service.debtEvent(id, 40000, '2026-01-02', account: a);
    expect(service.debtBalance(store.get('debt', id)!), 60000);
    expect(store.balance(a), 1040000);
    expect(store.flow('2026', 'income'), 0);
    expect(
      () => service.debtEvent(id, 70000, '2026-01-03'),
      throwsA(isA<LedgerException>()),
    );
  });
  test('category rename and delete preserve historical strings', () {
    service.saveCategory('expense', '식비');
    final parent = store.all('category').single;
    final e = expense();
    e['allocations'] = [
      service.allocation(90000, '식비', categoryId: parent['id'] as String),
    ];
    service.saveEntry(e);
    service.saveCategory('expense', '먹거리', id: parent['id'] as String);
    service.deleteCategory(parent['id'] as String);
    expect(store.allocations(e['id'] as String).single['category_name'], '식비');
    expect(store.flow('2026', 'expense'), 90000);
  });
  test('refund is negative expense and can be cancelled', () {
    final e = expense(amount: 10001);
    service.saveEntry(e);
    service.refund(e['id'] as String, 4000, a, '2026-01-13');
    expect(store.flow('2026', 'expense'), 6001);
    expect(store.flow('2026', 'income'), 0);
    final r = rows(store.get('entry', e['id'] as String)!['refunds']).single;
    service.voidChild('entry', e['id'] as String, 'refunds', r['id'] as String);
    expect(store.flow('2026', 'expense'), 10001);
  });
  Json rule({
    String start = '2026-01-31',
    String cycle = 'monthly',
    String type = 'transfer',
    int anchor = 31,
    int month = 1,
  }) => {
    'type': type,
    'amount': 50000,
    'account': a,
    'destination': b,
    'category_name': '급여',
    'subcategory_name': '월급',
    'category_id': null,
    'subcategory_id': null,
    'cycle': cycle,
    'start': start,
    'end': null,
    'effective': start,
    'anchor_day': anchor,
    'anchor_month': month,
    'memo': '자동',
  };
  Json recordOccurrence(
    String ruleId,
    String scheduled, {
    String? on,
    int amount = 50000,
  }) {
    final r = rows(store.get('rule', ruleId)!['revisions']).last;
    final kind = r['type'] as String;
    final entry = service.makeEntry(
      type: kind,
      amount: amount,
      account: r['account'] as String,
      destination: r['destination'] as String?,
      on: on ?? scheduled,
      allocations: (r['category_name'] as String).isEmpty
          ? []
          : [
              service.allocation(
                amount,
                r['category_name'] as String,
                subcategory: r['subcategory_name'] as String?,
              ),
            ],
    );
    service.linkOccurrence(entry, ruleId, scheduled);
    service.saveEntry(entry);
    return entry;
  }

  test(
    'forecast totals use calendar occurrences and avoid generated or skipped duplicates',
    () {
      final monthly = service.saveRule({
        ...rule(start: '2026-07-31', type: 'expense'),
        'end': '2026-09-30',
      });
      service.saveRule(
        rule(start: '2026-08-31', type: 'income', cycle: 'yearly', month: 8),
      );
      final checking = service.saveAccount(name: '이체 통장');
      service.saveRule({...rule(start: '2026-07-31'), 'destination': checking});
      service.skipOccurrence(store.get('rule', monthly)!, '2026-08-31');
      recordOccurrence(monthly, '2026-07-31');
      final july = service.plannedFlow('2026-07', asOf: '2026-07-31');
      expect(july['actual_expense'], 50000);
      expect(july['future_expense'], 0);
      expect(july['expected_expense'], 50000);
      expect(july['scheduled_transfer'], 50000);
      final year = service.plannedFlow('2026', asOf: '2026-07-31');
      expect(year['scheduled_expense'], 150000);
      expect(year['future_expense'], 50000);
      expect(year['expected_expense'], 100000);
      expect(year['expected_income'], 50000);
      expect(year['actual_regular_expense'], 50000);
      expect(year['expected_regular_expense'], 100000);
      expect(year['available'], -50000);
      expect(
        service.plannedFlow('2026-08', asOf: '2026-07-31')['expected_expense'],
        0,
      );
      expect(
        service.plannedFlow('2027', asOf: '2026-07-31')['expected_expense'],
        0,
      );
      expect(
        service.plannedFlow('2027', asOf: '2026-07-31')['expected_income'],
        50000,
      );
      store.save('rule', {...store.get('rule', monthly)!, 'deleted': true});
      final ended = service.plannedFlow('2026', asOf: '2026-07-31');
      expect(ended['actual_regular_expense'], 50000);
      expect(ended['expected_regular_expense'], 50000);
      expect(ended['future_expense'], 0);
    },
  );

  test('forecast for past periods is actual totals including refunds', () {
    final e = expense(amount: 10000);
    service.saveEntry(e);
    service.refund(e['id'] as String, 3000, a, '2026-01-13');
    expect(service.plannedFlow('2026-01')['expected_expense'], 7000);
    expect(service.plannedFlow('2026-01')['future_expense'], 0);
  });

  test('monthly and yearly rules preserve short-month anchors', () {
    final monthly = service.saveRule(rule());
    final yearly = service.saveRule(
      rule(start: '2024-02-29', cycle: 'yearly', anchor: 29, month: 2),
    );
    expect(
      service
          .dueDates(store.get('rule', monthly)!, '2026-03-31')
          .map((r) => r.$2),
      ['2026-01-31', '2026-02-28', '2026-03-31'],
    );
    expect(
      service
          .dueDates(store.get('rule', yearly)!, '2026-03-01')
          .map((r) => r.$2),
      ['2024-02-29', '2025-02-28', '2026-02-28'],
    );
    expect(store.all('entry'), isEmpty);
    expect(store.balance(a), 1000000);
  });

  test('custom intervals work across months, weeks and days', () {
    for (final (unit, start, anchor, end, expected) in [
      (
        'month',
        '2026-08-31',
        31,
        '2027-03-31',
        ['2026-08-31', '2026-10-31', '2026-12-31', '2027-02-28'],
      ),
      (
        'week',
        '2026-01-29',
        29,
        '2026-02-28',
        ['2026-01-29', '2026-02-12', '2026-02-26'],
      ),
      (
        'day',
        '2026-02-26',
        26,
        '2026-03-05',
        ['2026-02-26', '2026-02-28', '2026-03-02', '2026-03-04'],
      ),
    ]) {
      final id = service.saveRule({
        ...rule(start: start, anchor: anchor, cycle: 'custom'),
        'interval': 2,
        'interval_unit': unit,
      });
      final stored = store.get('rule', id)!;
      expect(service.dueDates(stored, end).map((r) => r.$2), expected);
      expect(
        service.dueDates(stored, end, from: expected[1]).map((r) => r.$2),
        expected.skip(1),
      );
    }
  });

  test(
    'actual amounts replace the forecast and the same slot cannot be reused',
    () {
      final id = service.saveRule(rule(start: '2026-07-31', type: 'expense'));
      service.saveRule(rule(start: '2026-07-31', type: 'income'));
      final before = service.plannedFlow('2026-07', asOf: '2026-07-31');
      expect(before['available'], 0);
      expect(before['actual_expense'], 0);
      expect(before['future_expense'], 50000);
      final actual = recordOccurrence(
        id,
        '2026-07-31',
        on: '2026-07-29',
        amount: 62500,
      );
      expect(
        () => recordOccurrence(id, '2026-07-31', amount: 62000),
        throwsA(isA<LedgerException>()),
      );
      final after = service.plannedFlow('2026-07', asOf: '2026-07-31');
      expect(after['available'], -12500);
      expect(after['expected_expense'], 62500);
      expect(after['actual_regular_expense'], 62500);
      final item = service
          .recurringItems('2026-07', asOf: '2026-07-31')
          .singleWhere((e) => e['actual'] == true);
      expect(item['date'], '2026-07-29');
      expect(item['scheduled_on'], '2026-07-31');
      expect(item['expected_amount'], 50000);
      store.remove('entry', actual['id'] as String);
      expect(
        service.plannedFlow('2026-07', asOf: '2026-07-31')['future_expense'],
        50000,
      );
    },
  );

  test('amount revisions keep the cadence and preserve linked history', () {
    final id = service.saveRule({
      ...rule(start: '2026-01-31', cycle: 'custom', type: 'expense'),
      'interval': 2,
      'interval_unit': 'month',
    });
    recordOccurrence(id, '2026-03-31', on: '2026-03-30', amount: 52000);
    final original = rows(store.get('rule', id)!['revisions']).last;
    service.saveRule({
      ...original,
      'effective': '2026-04-10',
      'amount': 64000,
    }, ruleId: id);
    final scheduled = service.dueDates(store.get('rule', id)!, '2026-07-31');
    expect(scheduled.map((e) => (e.$2, e.$1['amount'])), [
      ('2026-01-31', 50000),
      ('2026-03-31', 50000),
      ('2026-05-31', 64000),
      ('2026-07-31', 64000),
    ]);
    final actual = service.recurringItems('2026-03').single;
    expect(actual['expected_amount'], 50000);
    expect(actual['amount'], 52000);
    service.endRule(id);
    final ended = store.get('rule', id)!;
    expect(
      service
          .dueDates(ended, '2099-12-31')
          .every((r) => r.$2.compareTo(today()) < 0),
      isTrue,
    );
    expect(service.recurringItems('2026-03').single['id'], actual['id']);
  });

  test('a payment linked across months counts once in the planned period', () {
    final id = service.saveRule(rule(start: '2026-07-31', type: 'expense'));
    recordOccurrence(id, '2026-07-31', on: '2026-08-01', amount: 62000);
    final july = service.plannedFlow('2026-07', asOf: '2026-07-31');
    final august = service.plannedFlow('2026-08', asOf: '2026-08-15');
    expect(july['actual_expense'], 0);
    expect(july['expected_regular_expense'], 62000);
    expect(august['actual_expense'], 62000);
    expect(august['expected_regular_expense'], 50000);
    expect(august['expected_expense'], 50000);
  });

  test(
    'scheduled transfers enter the balance only when a real transfer is linked',
    () {
      final id = service.saveRule({
        ...rule(),
        'category_name': '',
        'subcategory_name': null,
      });
      expect(
        service.plannedFlow(
          '2026-01',
          asOf: '2026-01-12',
        )['scheduled_transfer'],
        50000,
      );
      expect(store.balance(b), 0);
      final forecast = service.plannedFlow('2026-01', asOf: '2026-01-12');
      expect(forecast['future_expense'], 50000);
      expect(forecast['available'], -50000);
      final entry = recordOccurrence(id, '2026-01-31', amount: 60000);
      expect(rows(entry['allocations']), isEmpty);
      expect(store.balance(b), 60000);
      expect(store.flow('2026', 'expense'), 0);
      final after = service.plannedFlow('2026-01', asOf: '2026-01-31');
      expect(after['actual_expense'], 0);
      expect(after['actual_regular_expense'], 60000);
      expect(after['future_expense'], 0);
      expect(after['expected_expense'], 60000);
      expect(after['available'], -60000);
    },
  );

  test('legacy savings transfers default in and can opt out by revision', () {
    final funding = service.saveAccount(name: '저축용 통장', liquid: false);
    final id = service.saveRule({
      ...rule(),
      'account': funding,
      'category_name': '',
      'subcategory_name': null,
    });
    final legacy = store.get('rule', id)!;
    final original = rows(legacy['revisions']).single
      ..remove('include_in_fixed_expenses');
    store.save('rule', {
      ...legacy,
      'revisions': [original],
    });
    expect(
      service.plannedFlow('2026-01', asOf: '2026-01-12')['future_expense'],
      50000,
    );
    recordOccurrence(id, '2026-01-31', on: '2026-02-01', amount: 60000);
    service.saveRule({
      ...original,
      'effective': '2026-02-01',
      'include_in_fixed_expenses': false,
    }, ruleId: id);
    expect(
      service.plannedFlow(
        '2026-01',
        asOf: '2026-02-01',
      )['expected_regular_expense'],
      60000,
    );
    expect(
      service.plannedFlow(
        '2026-02',
        asOf: '2026-02-01',
      )['expected_regular_expense'],
      0,
    );
    recordOccurrence(id, '2026-02-28', amount: 65000);
    expect(
      service.plannedFlow('2026-02', asOf: '2026-02-28')['expected_expense'],
      0,
    );
  });

  test('future recurring income is not money already received', () {
    service.saveRule(rule(start: '2099-01-31', type: 'income'));
    expect(store.balance(a), 1000000);
    expect(store.flow('2099', 'income'), 0);
  });

  test('concurrent edits retain common base in either delivery order', () {
    final e = expense(amount: 10000);
    service.saveEntry(e);
    final p = peer();
    final left = copyJson(e)..['memo'] = '왼쪽';
    final right = copyJson(e)..['memo'] = '오른쪽';
    service.saveEntry(left);
    LedgerService(p).saveEntry(right);
    store.merge(p.events.reversed.toList());
    p.merge(store.events.reversed.toList());
    final key = 'entry/${e['id']}';
    expect(store.conflicts.keys, contains(key));
    expect(store.get('entry', e['id'] as String)!['memo'], '모임');
    expect(p.get('entry', e['id'] as String)!['memo'], '모임');
    store.resolve(key, left);
    p.merge(store.events);
    expect(p.conflicts, isEmpty);
    expect(p.get('entry', e['id'] as String)!['memo'], '왼쪽');
  });
  test('independent full receipts conflict instead of over-receiving', () {
    final e = expense(
      shares: [
        {'id': 's1', 'person': '민수', 'amount': 60000},
      ],
    );
    service.saveEntry(e);
    final p = peer();
    service.receive(e['id'] as String, 's1', 60000, a, '2026-01-13');
    LedgerService(p).receive(e['id'] as String, 's1', 60000, a, '2026-01-13');
    store.merge(p.events);
    expect(store.conflicts, isNotEmpty);
    expect(store.balance(a), 910000);
    expect(store.flow('2026', 'expense'), 30000);
  });
  test(
    'invalid sync batch rolls back all changes and foreign ledgers are rejected',
    () {
      final p = peer();
      final e = expense(amount: 4000);
      service.saveEntry(e);
      final corrupt = copyJson(store.events.last)..['id'] = 'tampered';
      expect(
        () => p.merge([...store.events, corrupt]),
        throwsA(isA<LedgerException>()),
      );
      expect(p.all('entry'), isEmpty);
      final foreign = LedgerStore.memory();
      addTearDown(foreign.close);
      expect(
        () => foreign.merge(store.events),
        throwsA(isA<LedgerException>()),
      );
    },
  );
  test(
    'file persistence and backup restore retain amounts with new ledger identity',
    () {
      final e = expense();
      service.saveEntry(e);
      final backup = store.exportBackup();
      final folder = Directory.systemTemp.createTempSync('chagok-test-');
      final file = '${folder.path}/ledger.db';
      final disk = LedgerStore(file);
      disk.restoreBackup(backup);
      final newLedger = disk.ledgerId;
      expect(newLedger, isNot(store.ledgerId));
      disk.close();
      final reopened = LedgerStore(file);
      expect(reopened.balance(a), 910000);
      expect(reopened.ledgerId, newLedger);
      reopened.close();
      folder.deleteSync(recursive: true);
    },
  );
  test('xlsx roundtrip and string-only category import', () {
    service.saveEntry(expense(amount: 12000));
    final io = Interchange(service);
    final preview = io.preview(io.excelBytes(), 'xlsx');
    expect(preview.single.error, isNull);
    expect(preview.single.action, '변경 없음');
    service.saveCategory('expense', '식비', id: 'food');
    final original = store.all('entry').single;
    original['allocations'][0]['category_id'] = 'food';
    service.saveEntry(original);
    service.deleteCategory('food');
    expect(io.preview(io.excelBytes(), 'xlsx').single.action, '변경 없음');
    final csv = utf8.encode(
      '날짜,유형,금액,계좌,대분류,소분류,메모\r\n2026-01-02,지출,1234,생활비,옛 분류,옛 소분류,과거 기록\r\n',
    );
    final imported = io.preview(Uint8List.fromList(csv), 'csv');
    expect(imported.single.error, isNull);
    io.apply(imported);
    final allocation = store
        .allocations(imported.single.entry!['id'] as String)
        .single;
    expect(allocation['category_name'], '옛 분류');
    expect(allocation['category_id'], isNull);
  });
  test('sync retry is idempotent after upload acknowledgement loss', () async {
    final transport = MemoryTransport()..failOnce = true;
    final sync = SyncEngine(store, transport);
    await expectLater(sync.synchronize(), throwsA(isA<LedgerException>()));
    await sync.synchronize();
    final p = peer();
    await SyncEngine(p, transport).synchronize();
    expect(p.balance(a), store.balance(a));
    expect(store.unsent, 0);
  });
  test('restored ledger does not regenerate old recurring occurrences', () {
    final id = service.saveRule(rule());
    final edited = recordOccurrence(id, '2026-01-31', on: '2026-02-01');
    edited.remove('occurrence_linked');
    service.saveEntry(edited);
    final target = LedgerStore.memory();
    addTearDown(target.close);
    target.restoreBackup(store.exportBackup());
    final item = LedgerService(target).recurringItems('2026-01').single;
    expect(item['date'], '2026-02-01');
    expect(item['scheduled_on'], '2026-01-31');
    expect(target.all('entry').length, 1);
    expect(target.balance(a), store.balance(a));
  });
  test('skipping a future occurrence never affects current balances', () {
    final id = service.saveRule(rule(start: '2099-01-31'));
    service.skipOccurrence(store.get('rule', id)!, '2099-01-31');
    expect(store.balance(a), 1000000);
    expect(
      store.query('SELECT status FROM recurring_occurrences').single['status'],
      'skipped',
    );
    expect(service.nextOccurrence(store.get('rule', id)!)?.$2, '2099-02-28');
  });
  test('missing receipt account defers the whole financial aggregate', () {
    final other = peer();
    final before = store.events.map((e) => e['id']).toSet();
    final remote = LedgerService(other);
    final cash = remote.saveAccount(name: '새 통장');
    final e = expense(
      shares: [
        {'id': 'friend', 'person': '친구', 'amount': 60000},
      ],
    );
    remote.saveEntry(e);
    remote.receive(e['id'] as String, 'friend', 30000, cash, '2026-01-12');
    final changes = other.events
        .where((e) => !before.contains(e['id']))
        .toList();
    store.merge(changes.where((e) => e['kind'] != 'account').toList());
    expect(store.balance(a), 1000000);
    expect(store.pending, isNotEmpty);
    service.saveCategory('expense', '새 분류');
    store.merge(changes.where((e) => e['kind'] == 'account').toList());
    expect(store.balance(a), 910000);
    expect(store.balance(cash), 30000);
    expect(store.flow('2026-01', 'expense'), 30000);
    expect(store.pending, isEmpty);
  });
}

class MemoryTransport implements ChangeTransport {
  final List<Json> changes = [];
  bool failOnce = false;
  @override
  Future<List<Json>> read(String ledger) async => changes;
  @override
  Future<void> write(String ledger, List<Json> events) async {
    changes.addAll(events.map(copyJson));
    if (failOnce) {
      failOnce = false;
      throw const LedgerException('응답 유실');
    }
  }
}
