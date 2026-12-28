import '../printer/printer_settings_dialog.dart';
import '../printer/printer_service.dart';
import 'dart:async';
import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/services.dart';
import 'package:decimal/decimal.dart';
import '../../core/theme.dart';
import '../auth/auth_session.dart';
import 'live_catalog.dart';
import 'live_customer.dart';
import 'live_exchange.dart';
import 'package:intl/intl.dart';
import 'pos_bootstrap.dart';
import 'pos_widgets.dart';
import 'models.dart';
import 'pos_dialogs.dart';
import 'shift_dialog.dart';
import 'live_payment_dialog.dart';
import 'live_payment_service.dart';
import 'offline_checkout_service.dart';
import 'mixed_cash_tender.dart';
import 'offline_receipt.dart';
import 'offline_receipt_config.dart';
import 'offline_price_book.dart';
import 'offline_data_dialog.dart';
import 'offline_sync_progress.dart';
import 'live_payment_status_dialog.dart';
import 'live_hold_service.dart';
import 'live_hold_dialog.dart';
import 'live_recall_dialog.dart';
import 'package:uuid/uuid.dart';

/// Extract paid cart rates without treating ERPNext's appended same-item
/// free promotion rows as conflicting prices. The cart itself remains
/// unchanged so checkout can regenerate promotions exactly once.
({Map<(String, String), Decimal> rates, Map<(String, String), Decimal> freeQuantities})
verifiedPreviewPricing(List requested, List rows) {
  if (requested.isEmpty || rows.length < requested.length) {
    throw const FormatException('Missing invoice item pricing.');
  }
  final rates = <(String, String), Decimal>{};
  final freeQuantities = <(String, String), Decimal>{};
  for (var i = 0; i < requested.length; i++) {
    final original = requested[i];
    final row = rows[i];
    if (original is! Map || row is! Map ||
        original['item_code'] is! String || original['uom'] is! String ||
        row['item_code'] != original['item_code'] ||
        row['uom'] != original['uom'] || row['qty'] != original['qty']) {
      throw const FormatException('Invoice pricing does not match cart.');
    }
    final key = (row['item_code'] as String, row['uom'] as String);
    final rate = Decimal.parse(row['rate'].toString());
    if (rates.containsKey(key) || rate < Decimal.zero) {
      throw const FormatException('Ambiguous invoice item pricing.');
    }
    rates[key] = rate;
  }
  for (final row in rows.skip(requested.length)) {
    if (row is! Map || row['item_code'] is! String || row['uom'] is! String ||
        !rates.containsKey((row['item_code'] as String, row['uom'] as String)) ||
        Decimal.parse(row['qty'].toString()) <= Decimal.zero ||
        Decimal.parse(row['rate'].toString()) != Decimal.zero ||
        Decimal.parse(row['amount'].toString()) != Decimal.zero ||
        (row.containsKey('net_amount') &&
          Decimal.parse(row['net_amount'].toString()) != Decimal.zero)) {
      throw const FormatException('Unsupported additional promotion row.');
    }
    final key = (row['item_code'] as String, row['uom'] as String);
    freeQuantities[key] = (freeQuantities[key] ?? Decimal.zero) +
        Decimal.parse(row['qty'].toString());
  }
  return (rates: rates, freeQuantities: freeQuantities);
}

Map<(String, String), Decimal> verifiedPreviewRates(List requested, List rows) =>
    verifiedPreviewPricing(requested, rows).rates;

class LiveCartPage extends StatefulWidget {
  const LiveCartPage({super.key, required this.session, required this.setup, this.onRequiredShiftClosed});
  final Future<void> Function()? onRequiredShiftClosed;
  final AuthSession session;
  final PosBootstrap setup;

  @override
  State<LiveCartPage> createState() => _LiveCartPageState();
}

class _LiveCartPageState extends State<LiveCartPage> {
  late final _catalog = LiveCatalog(widget.session, widget.setup);
  final _query = TextEditingController();
  final _focus = FocusNode();
  final _customerQuery = TextEditingController();
  late final _customerService = LiveCustomerService(widget.session, widget.setup.currency);
  late Customer _customer = Customer(widget.setup.customer,
      widget.setup.customer.isEmpty ? 'Customer not configured' : widget.setup.customer,
      '', widget.setup.currency, '', '');

  // Check the actual authenticated ERPNext endpoint, not just Wi-Fi status.
  Timer? _connectionTimer;
  CancelToken? _connectionProbe;
  String _connectionStatus = 'Checking';
  bool _testOffline = false;
  int _connectionRevision = 0;
  late final InterceptorsWrapper _testNetworkGuard = InterceptorsWrapper(
    onRequest: (options, handler) {
      if (_testOffline) {
        handler.reject(_testConnectionError(options));
      } else {
        handler.next(options);
      }
    },
    onResponse: (response, handler) {
      if (_testOffline) {
        handler.reject(_testConnectionError(response.requestOptions));
      } else {
        handler.next(response);
      }
    },
  );

  DioException _testConnectionError(RequestOptions options) => DioException(
    requestOptions: options,
    type: DioExceptionType.connectionError,
    message: 'Offline test mode: ERPNext requests are blocked.',
  );

  bool get _canToggleTestOffline => mounted && !_busy && !_offlineSyncing &&
      (_testOffline || (!_paymentChecking && !_hasPendingPayment &&
          !_offlineSaveUncertain));

  void _toggleTestOffline() {
    if (!_canToggleTestOffline) return;
    _connectionRevision++;
    _connectionProbe?.cancel('Offline test mode changed');
    setState(() {
      _testOffline = !_testOffline;
      _connectionStatus = _testOffline ? 'Offline' : 'Checking';
      _offlineAutoAttempted = false;
    });
    // Keep lookups local until the next authenticated online probe succeeds.
    _catalog.localOnly = true;
    _customerService.localOnly = true;
    if (_testOffline) {
      unawaited(_loadExchange());
      if (_cart.isNotEmpty) {
        _schedulePreview(immediate: true);
      }
    } else {
      unawaited(_checkConnection());
    }
  }
  bool get _serverOffline => _connectionStatus == 'Offline';
  bool get _closeRequired => widget.setup.requiresShiftClose;

  Future<void> _checkConnection() async {
    if (!mounted || _testOffline || _connectionProbe != null) return;
    final revision = _connectionRevision;
    final token = CancelToken();
    _connectionProbe = token;
    final timeout = Timer(const Duration(seconds: 5), () {
      token.cancel('Connection probe timed out');
    });
    var status = 'Unavailable';
    try {
      final response = await widget.session.client.get<Map<String, dynamic>>(
        'api/method/frappe.auth.get_logged_user',
        cancelToken: token,
        options: Options(receiveTimeout: const Duration(seconds: 5)),
      );
      status = response.data?['message'] == widget.session.user
          ? 'Online' : 'Session expired';
    } on DioException catch (error) {
      final code = error.response?.statusCode;
      if (code == 401 || code == 403) {
        status = 'Session expired';
      } else if (code == null && (error.type == DioExceptionType.connectionError ||
          error.type == DioExceptionType.connectionTimeout ||
          error.type == DioExceptionType.receiveTimeout ||
          error.type == DioExceptionType.sendTimeout ||
          error.type == DioExceptionType.cancel)) {
        status = 'Offline';
      }
    } catch (_) {
      // An unexpected response is not proof of a usable connection.
    } finally {
      timeout.cancel();
      _connectionProbe = null;
    }
    if (!mounted || _testOffline) return;
    if (revision != _connectionRevision) {
      unawaited(_checkConnection());
      return;
    }
    _catalog.localOnly = status == 'Offline';
    _customerService.localOnly = status == 'Offline';
    final previous = _connectionStatus;
    if (previous != status) {
      setState(() => _connectionStatus = status);
    }
    if (status != 'Online') _offlineAutoAttempted = false;
    if (status == 'Offline' && previous != 'Offline') {
      unawaited(_loadExchange());
      if (!_busy && _cart.isNotEmpty) _schedulePreview(immediate: true);
    }
    if (status == 'Offline' && !_busy && _offlineQuote == null && _preview != null) {
      _schedulePreview(immediate: true);
    }
    // Recover totals automatically after a verified server reconnection.
    // Never replace a quote while the cashier is completing a payment.
    if (status == 'Online' && !_busy && !_hasPendingPayment) {
      if (_offlineQueueReady && _offlineRows.isNotEmpty && !_offlineAutoAttempted &&
          !_paymentChecking && !_offlineSyncing && !_offlineSaveUncertain) {
        _offlineAutoAttempted = true;
        unawaited(_syncOfflineSales());
      }
      if (_closeRequired) return;
      if (previous != 'Online' || (_pricingWanted.isNotEmpty && !_pricingSyncing)) {
        _queueOfflinePricing(includePresets: true);
      }
      if (previous != 'Online') unawaited(_syncReceiptConfig());
      if (previous != 'Online' || !_customerService.cacheReady) {
        unawaited(_syncCustomers());
      }
      if (previous != 'Online' || (_exchange == null && !_exchangeLoading)) {
        unawaited(_loadExchange());
      }
      if (_cart.isNotEmpty && (previous != 'Online' ||
          (!_previewLoading && _previewError != null))) {
        _schedulePreview(immediate: true);
      }
    }
  }

  Widget _connectionIndicator() {
    final online = _connectionStatus == 'Online';
    final color = online ? green : _connectionStatus == 'Checking'
        ? muted : const Color(0xffb45309);
    return Tooltip(
      message: _testOffline ? 'Offline test mode · click to go online'
          : 'Offline cash uses prepared customer prices or a verified exact cart quote.',
      child: TextButton.icon(
        onPressed: _testOffline
            ? (_canToggleTestOffline ? _toggleTestOffline : null)
            : _checkConnection,
        icon: Icon(online ? Icons.wifi : Icons.wifi_off, color: color, size: 16),
        label: Text(_testOffline ? 'Offline (Test)' : _connectionStatus,
          style: TextStyle(color: color, fontSize: 12)),
      ),
    );
  }

  bool _customerSyncing = false;
  String? _customerSyncError, _catalogSyncError;
  Future<void> _syncCustomers({bool force = false}) async {
    if (!mounted || _customerSyncing) return;
    setState(() { _customerSyncing = true; _customerSyncError = null; });
    try {
      await _customerService.syncCache(force: force);
    } catch (error) {
      if (mounted) setState(() => _customerSyncError = _diagnosticError(error));
      debugPrint('POS customer cache sync: ${error.runtimeType}');
    } finally {
      if (mounted) setState(() => _customerSyncing = false);
    }
  }

  bool _syncing = false;
  String _syncLabel = 'Preparing local catalog';
  OfflineSyncProgress? _catalogProgress;
  final _suggestions = ValueNotifier<List<LiveItem>>([]);
  Timer? _suggestionTimer;
  int _suggestionRevision = 0;
  String? _lastSuggestionTerm;
  bool _suggestionRunning = false;
  String? _queuedSuggestion;

  Future<void> _syncCatalog({bool force = false}) async {
    if (_syncing) return;
    setState(() {
      _syncing = true;
      _syncLabel = 'Preparing local catalog';
      _catalogProgress = null;
      _catalogSyncError = null;
    });
    try {
      final watch = Stopwatch()..start();
      await _catalog.local.sync((_) {}, force: force, onScanProgress: (progress) {
        if (mounted) {
          setState(() {
            _catalogProgress = progress;
            _syncLabel = 'Catalog: ${progress.label}';
          });
        }
      });
      _catalog.clearExactCache();
      if (mounted) {
        setState(() {
          for (var i = 0; i < _cart.length; i++) {
            final row = _cart[i];
            _cart[i] = (item: _catalog.withLocalPrices(row.item), qty: row.qty);
          }
        });
      }
      if (kDebugMode) debugPrint('POS_SCAN catalog_ready=${_catalog.local.ready} prepare_ms=${watch.elapsedMilliseconds}');
      if (mounted) setState(() => _syncLabel = _catalog.local.ready ? 'Local catalog ready' : 'Online search');
    } catch (error) {
      if (mounted) {
        setState(() {
          _syncLabel = 'Sync failed · Online search available';
          _catalogSyncError = _diagnosticError(error);
        });
      }
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  void _clearSuggestions() {
    _suggestionTimer?.cancel();
    _suggestionRevision++;
    _queuedSuggestion = null;
    _lastSuggestionTerm = null;
    if (_suggestions.value.isNotEmpty) _suggestions.value = [];
  }

  void _updateSuggestions() {
    if (!mounted) return;
    final term = _query.text.trim();
    // TextEditingController also notifies on caret/selection changes.
    if (_lastSuggestionTerm == term) return;
    _clearSuggestions();
    _lastSuggestionTerm = term;
    if (_busy || term.length < 2) return;
    _suggestionTimer = Timer(const Duration(milliseconds: 150), () {
      _queuedSuggestion = term;
      _runSuggestions();
    });
  }

  Future<void> _runSuggestions() async {
    if (_suggestionRunning) return;
    _suggestionRunning = true;
    try {
      while (mounted && _queuedSuggestion != null) {
        final term = _queuedSuggestion!;
        _queuedSuggestion = null;
        final revision = _suggestionRevision;
        if (_busy || _query.text.trim() != term) continue;
        try {
          final rows = await _catalog.suggestions(term);
          if (mounted && !_busy && revision == _suggestionRevision &&
              _query.text.trim() == term) {
            _suggestions.value = rows;
          }
        } catch (error) {
          debugPrint('Local item suggestions: $error');
          // Exact search / online fallback remains available via Enter.
        }
      }
    } finally {
      _suggestionRunning = false;
    }
  }

  LiveExchange? _exchange;
  bool _exchangeLoading = false;
  String? _exchangeError;
  String get _primaryCurrency => LiveExchange.supports(widget.setup.currency) &&
      LiveExchange.supports(_customer.currency) ? _customer.currency : widget.setup.currency;
  String? get _secondaryCurrency => switch (_primaryCurrency) {
    'USD' => 'KHR',
    'KHR' => 'USD',
    _ => null,
  };

  Future<void> _loadExchange() async {
    if (_exchangeLoading || !LiveExchange.supports(widget.setup.currency)) return;
    setState(() {
      _exchangeLoading = true;
      _exchangeError = null;
    });
    try {
      final exchange = _serverOffline
          ? await LiveExchange.loadCached(widget.session, widget.setup.company)
          : await LiveExchange.load(widget.session, company: widget.setup.company);
      if (exchange == null) {
        throw const FormatException('No valid cached exchange rate.');
      }
      if (mounted) setState(() => _exchange = exchange);
    } catch (_) {
      LiveExchange? cached;
      if (_serverOffline) {
        try {
          cached = await LiveExchange.loadCached(widget.session, widget.setup.company);
        } catch (_) {
          // Missing or unreadable cache is not a valid exchange rate.
        }
      }
      if (mounted) {
        setState(() {
          _exchange = cached;
          _exchangeError = cached == null
              ? 'USD/KHR exchange rate unavailable. Check ERPNext Currency Exchange.' : null;
        });
      }
    } finally {
      if (mounted) setState(() => _exchangeLoading = false);
    }
  }

  Decimal? _converted(Decimal amount, String target) {
    final source = _primaryCurrency;
    if (target == source) return amount;
    return _exchange?.convert(amount, source, target);
  }

  String _displayPrice(Decimal amount, String currency) {
    final converted = _converted(amount, currency);
    final formatted = _money(converted, currency);
    return converted != null && currency != _primaryCurrency ? '≈ $formatted' : formatted;
  }

  String _listedDisplay(Map<String, Decimal?> prices, String currency) {
    final exact = prices[currency];
    if (exact != null) return _money(exact, currency);
    for (final entry in prices.entries) {
      final value = entry.value;
      if (value == null || entry.key == currency) continue;
      final estimate = _exchange?.convert(value, entry.key, currency);
      if (estimate != null) return '≈ ${_money(estimate, currency)}';
    }
    return '—';
  }

  Widget _dualAmount(Decimal? amount, {bool bold = false, bool large = false,
      Map<String, Decimal?>? listed}) {
    final currencies = [_primaryCurrency, ?_secondaryCurrency];
    Widget amountLine(String currency, {required bool secondaryLine}) {
      // The selected currency always occupies the primary row.
      // Row heights depend only on position, never on the currency or amount.
      final fontSize = secondaryLine ? (large ? 22.0 : 11.0) : (large ? 54.0 : 14.0);
      return SizedBox(
        height: fontSize * 1.4,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerRight,
          child: Text(
            listed != null ? _listedDisplay(listed, currency) :
                 amount == null ? '—' : _displayPrice(amount, currency),
            style: TextStyle(
              fontSize: fontSize,
              color: secondaryLine ? muted : (large ? green : null),
              fontWeight: !secondaryLine && (bold || large) ? FontWeight.bold : FontWeight.normal,
            ),
          ),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        for (final currency in currencies)
          amountLine(currency, secondaryLine: currency != _primaryCurrency),
      ],
    );
  }

  @override
  void initState() {
    super.initState();
    widget.session.client.interceptors.add(_testNetworkGuard);
    unawaited(_restoreReceiptConfig());
    if (_closeRequired) {
      _checkConnection();
      _connectionTimer = Timer.periodic(const Duration(seconds: 10), (_) => _checkConnection());
      _refreshPendingPayment();
      unawaited(_refreshOfflineQueue());
      _loadHeldSales();
      return;
    }
    unawaited(_syncCustomers());
    unawaited(_restoreInitialPrices());
    _checkConnection();
    _connectionTimer = Timer.periodic(const Duration(seconds: 10), (_) => _checkConnection());
    _loadDefaultCustomer();
    _loadExchange();
    _refreshPendingPayment();
    unawaited(_refreshOfflineQueue());
    _loadHeldSales();
    _query.addListener(_updateSuggestions);
    _syncCatalog();
    if (widget.setup.customer.trim().isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_busy && _customer.code.trim().isEmpty &&
            ModalRoute.of(context)?.isCurrent == true) {
          _chooseCustomer();
        }
      });
    }
  }

  Future<void> _loadDefaultCustomer() async {
    try {
      final customer = await _customerService.getDefault(widget.setup.customer);
      if (mounted && customer != null && customer.code.trim().isNotEmpty &&
          _recalledId == null && _customer.code == widget.setup.customer) {
        setState(() => _customer = customer);
        _queueOfflinePricing();
        _schedulePreview(immediate: true);
      }
    } catch (_) {
      // Default customer details may be unavailable; manual selection remains available.
    }
  }

  Future<void> _chooseCustomer() async {
    if (_busy || _paymentLocked()) return;
    setState(() => _busy = true);
    try {
      final query = _customerQuery.text.trim();
      Customer? selected;
      if (query.isNotEmpty) {
        try {
          selected = await _customerService.findUniqueExact(query);
        } catch (_) {
          if (!mounted) return;
          _showSearchError('Unable to verify customer. Check connection and Customer read permission.');
          return;
        }
      }
      if (!mounted) return;
      selected ??= await showDialog<Customer>(
        context: context,
        builder: (_) => LiveCustomerDialog(service: _customerService, initial: query),
      );
      if (!mounted || selected == null) return;
      final customer = selected;
      setState(() {
        _customer = customer;
        _customerQuery.clear();
      });
      _queueOfflinePricing();
      _schedulePreview(immediate: true);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _focus.requestFocus();
      }
    }
  }
  static const int _pageSize = 10;
  int _page = 0, _selected = -1;
  int get _pages => _cart.isEmpty ? 1 : (_cart.length / _pageSize).ceil();
  int get _qty => _cart.fold(0, (sum, row) => sum + row.qty);
  final _cart = <({LiveItem item, int qty})>[];
  bool _busy = false;
  void _showSearchError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  void dispose() {
    widget.session.client.interceptors.remove(_testNetworkGuard);
    _connectionTimer?.cancel();
    _connectionProbe?.cancel('POS closed');
    _previewTimer?.cancel();
    _previewRevision++;
    _query.removeListener(_updateSuggestions);
    _suggestionTimer?.cancel();
    _suggestionRevision++;
    _queuedSuggestion = null;
    _suggestions.dispose();
    _catalog.local.close();
    _query.dispose();
    _focus.dispose();
    _customerQuery.dispose();
    super.dispose();
  }

  bool _canAdd(LiveItem item) => item.rate != null &&
      item.rate!.isFinite && item.rate! >= 0 &&
      item.currency == widget.setup.currency && item.uom.isNotEmpty;

  // Keep confirmed unit rates by customer and currency, not by display order.
  // Quantity edits can then redraw immediately without waiting for the API.
  final _rates = <(String, String, String, String), Decimal>{};
  final _lastAdjustments = <(String, String), ({Decimal discount, Decimal tax})>{};
  String _customerKey(String customer) => customer.trim().toLowerCase();

  String? _pricingCustomer(String currency) =>
      currency == _primaryCurrency ? _customer.code : _comparisonCustomer;

  Decimal? _unitRate(LiveItem item, String currency) {
    final customer = _pricingCustomer(currency);
    if (customer != null) {
      final rate = _rates[(_customerKey(customer), currency, item.code, item.uom)];
      if (_serverOffline) {
        final verified = currency == _primaryCurrency ? _preview : _secondaryPreview;
        if (verified != null && rate != null) return rate;
        final bookRate = _offlinePrices.book(customer, currency)?.preparedRate(item.code, item.uom, 1);
        if (bookRate != null) return bookRate;
      } else if (rate != null) {
        return rate;
      }
    }
    final rate = item.priceFor(currency);
    return rate == null ? null : Decimal.tryParse(rate.toString());
  }

  Map<String, Decimal?> _linePrices(LiveItem item, int qty) => {
    for (final currency in [_primaryCurrency, ?_secondaryCurrency])
      currency: _unitRate(item, currency) == null
        ? null : _unitRate(item, currency)! * Decimal.fromInt(qty),
  };

  Decimal? _localSubtotal(String currency) {
    var total = Decimal.zero;
    for (final row in _cart) {
      final rate = _unitRate(row.item, currency);
      if (rate == null) return null;
      total += rate * Decimal.fromInt(row.qty);
    }
    return total;
  }

  Timer? _previewTimer;
  int _previewRevision = 0;
  ({Decimal subtotal, Decimal discount, Decimal tax, Decimal total})? _preview;
  String? _previewError;
  bool _previewLoading = false;
  Map<(String, String), Decimal> _onlineFreeQuantities = {};
  bool _comparisonLoading = false;
  String? _comparisonError;
  ({Decimal subtotal, Decimal discount, Decimal tax, Decimal total})? _secondaryPreview;

  String? get _comparisonCustomer {
    final code = _customerKey(_customer.code);
    final other = _secondaryCurrency;
    if (other == null) return null;
    if (code != 'walk in usd' && code != 'walk in khr') return null;
    return 'Walk In $other';
  }

  Decimal? _subtotalFor(String currency) =>
      (currency == _primaryCurrency ? _preview : _secondaryPreview)?.subtotal
      ?? _localSubtotal(currency);

  Decimal? _adjustmentFor(String currency, {required bool tax}) {
    if (_cart.isEmpty) return Decimal.zero;
    final preview = currency == _primaryCurrency ? _preview : _secondaryPreview;
    if (preview != null) return tax ? preview.tax : preview.discount;
    final customer = _pricingCustomer(currency);
    if (customer == null) return null;
    if (_serverOffline) return null;
    final last = _lastAdjustments[(_customerKey(customer), currency)];
    return last == null ? null : (tax ? last.tax : last.discount);
  }

  Decimal? _totalFor(String currency) {
    if (_serverOffline) {
      return (currency == _primaryCurrency ? _preview : _secondaryPreview)?.total;
    }
    final preview = currency == _primaryCurrency ? _preview : _secondaryPreview;
    if (preview != null) return preview.total;
    final subtotal = _subtotalFor(currency);
    if (subtotal == null) return null;
    return subtotal - (_adjustmentFor(currency, tax: false) ?? Decimal.zero)
        + (_adjustmentFor(currency, tax: true) ?? Decimal.zero);
  }

  Map<String, Decimal?> _summaryPrices(Decimal? Function(String) value) => {
    for (final currency in [_primaryCurrency, ?_secondaryCurrency])
      currency: value(currency),
  };

  Future<void> _loadSecondaryPreview(int revision, String customer, String currency, String items) async {
    try {
      final response = await widget.session.client.post<Map<String, dynamic>>(
        'api/method/bcn_pos_preview_totals',
        data: {'pos_profile': widget.setup.profile, 'customer': customer, 'items': items},
        options: Options(contentType: Headers.jsonContentType),
      );
      if (!mounted || revision != _previewRevision) return;
      final data = response.data?['message'];
      if (data is! Map || data['invoice_currency'] != currency ||
          (widget.setup.priceLists.containsKey(currency) &&
              data['selling_price_list'] != widget.setup.priceLists[currency]) ||
          data['invoice_totals'] is! Map || data['items'] is! List) {
        throw const FormatException('Invalid comparison pricing response.');
      }
      final totals = data['invoice_totals'] as Map;
      final lines = verifiedPreviewRates(jsonDecode(items) as List, data['items'] as List);
      Decimal amount(String key) => Decimal.parse(totals[key].toString());
      final preview = (subtotal: amount('subtotal'), discount: amount('discount'),
        tax: amount('additional_tax'), total: amount('grand_total'));
      setState(() {
        _secondaryPreview = preview;
        for (final entry in lines.entries) {
          _rates[(_customerKey(customer), currency, entry.key.$1, entry.key.$2)] = entry.value;
        }
        _lastAdjustments[(_customerKey(customer), currency)] =
            (discount: preview.discount, tax: preview.tax);
        _comparisonLoading = false;
        _comparisonError = null;
      });
    } catch (error) {
      // A comparison must never prevent checkout in the selected currency.
      debugPrint('POS comparison preview: $error');
      if (mounted && revision == _previewRevision) {
        setState(() {
          _comparisonLoading = false;
          _comparisonError = 'Comparison unavailable · check alternate customer pricing';
        });
      }
    }
  }

  Decimal? get _displayTotal => _totalFor(_primaryCurrency);

  void _refreshTotals() {
    _schedulePreview(immediate: true);
    _loadExchange();
    _restoreScanFocus();
  }

  void _schedulePreview({bool immediate = false}) {
    _previewTimer?.cancel();
    final revision = ++_previewRevision;
    if (!mounted) return;
    setState(() {
      _preview = null;
      _onlineFreeQuantities = {};
      _secondaryPreview = null;
      _comparisonError = null;
      _comparisonLoading = _cart.isNotEmpty && _comparisonCustomer != null;
      if (_cart.isEmpty) {
        _recalledId = null;
        _rates.clear();
        _lastAdjustments.clear();
      }
      _previewError = null;
      _previewLoading = _cart.isNotEmpty;
    });
    if (_cart.isEmpty) return;
    if (_serverOffline) {
      _applyOfflinePreview();
      return;
    }
    if (immediate) {
      _loadPreview(revision);
      return;
    }
    _previewTimer = Timer(const Duration(milliseconds: 500), () {
      _loadPreview(revision);
    });
  }

  Future<void> _loadPreview(int revision) async {
    if (!mounted || revision != _previewRevision) return;
    if (_serverOffline) { _applyOfflinePreview(); return; }
    if (_connectionStatus == 'Online') unawaited(_prepareOfflineQuote(revision));
    final customerCode = _customer.code.trim();
    if (customerCode.isEmpty) {
      setState(() {
        _preview = null;
        _previewLoading = false;
        _previewError = 'Select a customer (F6) before calculating totals';
      });
      return;
    }
    final items = jsonEncode(_cart.map((row) => {
      'item_code': row.item.code, 'uom': row.item.uom, 'qty': row.qty,
    }).toList());
    final comparison = _comparisonCustomer;
    final other = _secondaryCurrency;
    if (comparison != null && other != null) {
      unawaited(_loadSecondaryPreview(revision, comparison, other, items));
    }
    try {
      final response = await widget.session.client.post<Map<String, dynamic>>(
        'api/method/bcn_pos_preview_totals',
        data: {
          'pos_profile': widget.setup.profile,
          'customer': customerCode,
          'items': items,
        },
        options: Options(contentType: Headers.jsonContentType),
      );
      if (!mounted || revision != _previewRevision) return;
      final data = response.data?['message'];
      if (data is! Map || data['currency'] != widget.setup.currency) {
        throw const FormatException('Invalid totals preview.');
      }
      final totals = data['invoice_totals'];
      final lines = data['items'];
      if (data['invoice_currency'] != _primaryCurrency || totals is! Map || lines is! List) {
        throw const FormatException('Invoice currency or pricing response mismatch.');
      }
      final pricing = verifiedPreviewPricing(jsonDecode(items) as List, lines);
      Decimal amount(String key) => Decimal.parse(totals[key].toString());
      final subtotal = amount('subtotal');
      final discount = amount('discount');
      final tax = amount('additional_tax');
      final total = amount('grand_total');
      setState(() {
        _preview = (subtotal: subtotal, discount: discount, tax: tax, total: total);
        _onlineFreeQuantities = pricing.freeQuantities;
        for (final entry in pricing.rates.entries) {
          _rates[(_customerKey(customerCode), _primaryCurrency, entry.key.$1, entry.key.$2)] = entry.value;
        }
        _lastAdjustments[(_customerKey(customerCode), _primaryCurrency)] =
            (discount: discount, tax: tax);
        _previewLoading = false;
      });
    } catch (error) {
      if (!mounted || revision != _previewRevision) return;
      setState(() {
        _preview = null;
        _onlineFreeQuantities = {};
        _previewLoading = false;
        _previewError = error is FormatException
            ? 'Totals unavailable · ${error.message}'
            : 'Totals unavailable · check ERPNext preview API';
      });
      if (error is DioException) {
        final body = error.response?.data;
        final type = body is Map ? body['exc_type'] : null;
        final status = error.response?.statusCode;
        final uri = error.requestOptions.uri;
        debugPrint('POS totals preview: HTTP $status ${uri.scheme}://${uri.host}${uri.path}');
        debugPrint('POS totals preview response: $body');
        if (mounted && revision == _previewRevision) {
          setState(() => _previewError = 'Totals unavailable · HTTP ${status ?? "network"}${type == null ? "" : " ($type)"}');
        }
      } else {
        debugPrint('POS totals preview: $error');
      }
    }
  }

  final _pendingScans = <String>[];
  bool _searching = false;

  Future<void> _search() async {
    if ((_busy && !_searching) || _paymentLocked()) return;
    final term = _query.text.trim();
    if (_searching && term.isEmpty) return;
    if (kDebugMode) debugPrint('POS_SCAN submitted length=${term.length} queued=${_pendingScans.length}');
    _query.clear();
    _clearSuggestions();
    _pendingScans.add(term);
    _focus.requestFocus();
    if (_searching) return;

    setState(() {
      _searching = true;
      _busy = true;
    });

    try {
      while (mounted && _pendingScans.isNotEmpty) {
        final next = _pendingScans.removeAt(0);
        try {
          await _processSearch(next);
        } catch (error) {
          _showSearchError(LiveCatalog.describe(error));
        }
      }
    } finally {
      _pendingScans.clear();
      if (mounted) {
        setState(() {
          _searching = false;
          _busy = false;
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_busy) {
            _focus.requestFocus();
          }
        });
      }
    }
  }

  Future<void> _processSearch(String term) async {
    final watch = Stopwatch()..start();
    final cached = _catalog.cachedExact(term);
    if (cached != null && _canAdd(cached)) {
      _addItem(cached);
      _logScanFrame(watch, 'ram_cache');
      return;
    }
    final rows = await _catalog.search(term);
    if (!mounted) return;
    final exact = _catalog.exactMatch(term, rows);
    LiveItem? item;
    if (exact != null && _canAdd(exact)) {
      item = exact;
      _catalog.rememberExact(term, exact);
    } else if (exact != null && exact.rate == null) {
      await showDialog<void>(context: context, builder: (_) => _MissingPriceDialog(
        item: exact, priceList: widget.setup.priceList));
      return;
    } else if (rows.isEmpty) {
      _showSearchError('No items found: $term');
      return;
    } else {
      item = await showDialog<LiveItem>(
        context: context,
        builder: (_) => _ItemResults(
          catalog: _catalog,
          term: term,
          initial: rows,
          canAdd: _canAdd,
          exchange: _exchange,
        ),
      );
    }
    if (!mounted || item == null) return;
    _addItem(item);
    _logScanFrame(watch, 'lookup');
    _focus.requestFocus();
  }

  void _logScanFrame(Stopwatch watch, String source) {
    if (!kDebugMode) return;
    debugPrint('POS_SCAN source=$source cart_updated_ms=${watch.elapsedMicroseconds / 1000}');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) debugPrint('POS_SCAN source=$source frame_ms=${watch.elapsedMicroseconds / 1000}');
    });
  }

  void _addItem(LiveItem item) {
    if (_paymentLocked()) return;
    setState(() {
      final index = _cart.indexWhere((row) =>
          row.item.code == item.code &&
          row.item.uom == item.uom);
      final qty = index < 0 ? 1 : _cart.removeAt(index).qty + 1;
      _cart.insert(0, (item: item, qty: qty));
      _page = 0;
      _selected = 0;
    });
    _schedulePreview();
  }

  void _restoreScanFocus() {
    if (!mounted || _busy || _closeRequired) return;
    _focus.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_busy && ModalRoute.of(context)?.isCurrent == true) {
        _focus.requestFocus();
      }
    });
  }

  void _quantity(int index, int qty) {
    if (_busy || index < 0 || index >= _cart.length || _paymentLocked()) return;
    setState(() {
      final row = _cart[index];
      if (qty <= 0) {
        _cart.removeAt(index);
        _selected = -1;
        if (_page >= _pages) _page = _pages - 1;
      } else {
        _cart[index] = (item: row.item, qty: qty);
        _selected = index;
      }
    });
    _schedulePreview();
    _restoreScanFocus();
  }

  late final _holdService = LiveHoldService(widget.session, widget.setup);
  List<HeldSale> _held = [];
  bool _holdsReady = false;
  String? _recalledId;
  bool get _holdActionsReady => !_busy && _holdsReady && _offlineQueueReady &&
      !_paymentChecking && !_hasPendingPayment && !_offlineSyncing && !_offlineSaveUncertain &&
      (_connectionStatus == 'Online' || _serverOffline);
  bool get _canHold => _holdActionsReady && _cart.isNotEmpty &&
      (_serverOffline || (!_previewLoading && _preview != null && _displayTotal != null));
  bool get _canRecall => _holdActionsReady && _cart.isEmpty && _held.isNotEmpty;

  HeldSale? get _recalledHold => _held.where((sale) => sale.id == _recalledId).firstOrNull;
  bool get _offlineRecallAllowed => _recalledId == null ||
      _recalledHold?.offlineRecallSafe == true;

  Future<void> _setHoldRecallSafe(String id, bool value) async {
    final sale = _held.where((row) => row.id == id).firstOrNull;
    if (sale == null) {
      throw const FormatException('Held sale is missing from local storage.');
    }
    if (sale.offlineRecallSafe == value) return;
    final next = _held.map((row) =>
      row.id == id ? row.withOfflineRecallSafe(value) : row).toList();
    await _holdService.save(next);
    if (mounted) setState(() => _held = next);
  }

  Future<void> _loadHeldSales() async {
    try {
      final sales = await _holdService.load();
      final paid = await _offlineCheckout.store.recordedRequestIds();
      final unpaid = sales.where((sale) => !paid.contains(sale.id)).toList();
      if (unpaid.length != sales.length) {
        // Recover after a crash between the outbox commit and hold removal.
        try {
          await _holdService.save(unpaid);
        } catch (error) {
          debugPrint('Paid hold cleanup: $error');
        }
      }
      if (mounted) setState(() { _held = unpaid; _holdsReady = true; });
    } catch (error) {
      _showSearchError('Cannot read held sales. Do not clear application data.');
      debugPrint('Held sales: $error');
    }
  }

  Future<void> _holdSale() async {
    if (!_canHold) return;
    if (_customer.code.trim().isEmpty) {
      _showSearchError('Select a customer before holding a sale.');
      return;
    }
    setState(() => _busy = true);
    var saved = false;
    try {
      final id = _recalledId ?? const Uuid().v4();
      if (await _offlineCheckout.store.hasRequest(id)) {
        if (mounted) _showSearchError('This sale is already paid locally. Do not hold it again.');
        return;
      }
      if (!mounted) return;
      final customer = _customer;
      final lines = List<HeldLine>.of(_cart);
      final total = _serverOffline ? _offlineQuote?.total : _displayTotal;
      if (!_serverOffline && total == null) return;
      final primary = _primaryCurrency;
      final secondary = _secondaryCurrency;
      final amount = total == null ? 'Not verified' : _money(total, primary);
      final otherAmount = secondary == null || total == null
          ? null : _money(_converted(total, secondary), secondary);
      final previous = _held.where((sale) => sale.id == id).firstOrNull;
      final remark = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (_) => LiveHoldDialog(
          customer: customer.name,
          lineCount: lines.length,
          qty: lines.fold<int>(0, (sum, row) => sum + row.qty),
          amount: amount,
          secondaryAmount: otherAmount,
          initialRemark: previous?.remark ?? '',
          offline: _serverOffline,
        ),
      );
      if (!mounted || remark == null) return;
      final now = DateTime.now();
      final number = previous != null && previous.number.isNotEmpty
          ? previous.number : await _holdService.nextNumber(now, _held);
      if (!mounted) return;
      final sale = HeldSale(id: id, created: now.toIso8601String(),
        customer: customer, lines: lines, total: total?.toString() ?? '',
        totalCurrency: primary, remark: remark, number: number,
        offlineRecallSafe: previous?.offlineRecallSafe ?? (_recalledId == null));
      final next = [sale, ..._held.where((s) => s.id != id)];
      try {
        await _holdService.save(next);
      } catch (_) {
        // A storage write can report failure after persisting the hold.
        // Verify before leaving a second payable copy of the cart on screen.
        List<HeldSale> persisted;
        try {
          persisted = await _holdService.load();
        } catch (_) {
          if (mounted) setState(() => _holdsReady = false);
          throw const FormatException('Hold save uncertain. Restart and check held sales before payment.');
        }
        final stored = persisted.where((row) => row.id == id).firstOrNull;
        if (stored == null || jsonEncode(stored.toMap()) != jsonEncode(sale.toMap())) {
          rethrow;
        }
      }
      saved = true;
      if (!mounted) return;
      setState(() {
        _held = next;
        _recalledId = null;
        _cart.clear();
        _selected = -1;
        _page = 0;
        _query.clear();
        _clearSuggestions();
      });
      _schedulePreview();
      await showPaymentNotice(context, notice: PaymentNotice.holdSuccess,
        invoice: sale.displayNumber,
        amount: amount, secondaryAmount: otherAmount,
        message: remark.isEmpty ? null : remark);
    } catch (error) {
      debugPrint('Hold sale: $error');
      if (!mounted) return;
      if (saved) {
        _showSearchError('Sale held on this device.');
      } else {
        await showPaymentNotice(context, notice: PaymentNotice.holdFailed,
          message: _holdsReady ? 'Could not save sale. Cart retained.' :
             'Hold save uncertain. Restart and check held sales before payment.');
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _restoreScanFocus();
      }
    }
  }

  Future<void> _recallSale() async {
    if (!_canRecall || _paymentLocked()) return;
    if (_cart.isNotEmpty) {
      _showSearchError('Hold or complete the current sale before recalling another.');
      return;
    }
    if (_held.isEmpty) return;
    setState(() => _busy = true);
    try {
      final sale = await showDialog<HeldSale>(
        context: context,
        barrierDismissible: false,
        builder: (_) => LiveRecallDialog(
          sales: _held,
          currency: widget.setup.currency,
          exchange: _exchange,
          offline: _serverOffline,
          onDelete: _removeHeldSale,
        ),
      );
      if (!mounted || sale == null) return;
      if (sale.lines.any((row) => !_canAdd(row.item))) {
        _showSearchError('Held sale contains incompatible item prices.');
        return;
      }
      // Paid offline requests remain in SQLite even after successful sync.
      if (await _offlineCheckout.store.hasRequest(sale.id)) {
        await _removeHeldSale(sale.id);
        if (mounted) _showSearchError('This sale is already paid locally.');
        return;
      }
      if (!mounted) return;
      if (_serverOffline) {
        if (!sale.offlineRecallSafe) {
          _showSearchError('Reconnect to verify this held sale before recall.');
          return;
        }
      } else {
        if (_connectionStatus != 'Online') {
          _showSearchError('ERPNext connection is not verified.');
          return;
        }
        final status = await widget.session.client.post<Map<String, dynamic>>(
          'api/method/bcn_pos_complete_payment',
          data: {'action': 'status', 'request_id': sale.id, 'pos_profile': widget.setup.profile},
          options: Options(contentType: Headers.jsonContentType),
        );
        if (!mounted) return;
        final result = status.data?['message'];
        if (result is! Map || result['request_id'] != sale.id) {
          throw const FormatException('Unverified held sale status');
        }
        if (result['status'] == 'Submitted') {
          await _removeHeldSale(sale.id);
          if (mounted) _showSearchError('This sale was already paid: ${result['name']}');
          return;
        }
        if (result['status'] != 'Missing') {
          _showSearchError('Existing invoice requires administrator review.');
          return;
        }
        await _setHoldRecallSafe(sale.id, true);
      }
      if (!mounted) return;
      setState(() {
        _recalledId = sale.id;
        _customer = sale.customer;
        _cart.addAll(sale.lines);
        _page = 0;
        _selected = 0;
        _query.clear();
        _clearSuggestions();
      });
      _schedulePreview(immediate: true);
    } catch (error) {
      _showSearchError('Recall failed. Saved sale retained. Check connection.');
      debugPrint('Recall sale: $error');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _restoreScanFocus();
      }
    }
  }

  Future<void> _removeHeldSale(String id) async {
    final next = _held.where((sale) => sale.id != id).toList();
    await _holdService.save(next);
    if (mounted) setState(() => _held = next);
  }

  late final _paymentService = LivePaymentService(widget.session, widget.setup.profile);
  bool _paymentChecking = true;
  bool _hasPendingPayment = false;
  String? _pendingCartId;
  Map<String, dynamic>? _lastReceipt;

  Future<void> _refreshPendingPayment() async {
    try {
      final pending = await _paymentService.pending();
      if (mounted) {
        setState(() {
          _hasPendingPayment = pending != null;
          _paymentChecking = false;
          if (pending == null) {
            _pendingCartId = null;
          }
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _hasPendingPayment = true;
          _paymentChecking = false;
        });
        _showSearchError(LivePaymentService.describe(error));
      }
    }
  }

  bool _paymentLocked() {
    if (_paymentChecking || _hasPendingPayment) {
      _showSearchError('Check or resolve the previous payment with F8 first.');
      return true;
    }
    return false;
  }

  late final _offlineCheckout = OfflineCheckoutService(widget.session, widget.setup);
  OfflineReceiptConfig? _receiptConfig;
  bool _receiptConfigSyncing = false;
  String? _receiptConfigError;
  late final _offlinePrices = OfflinePriceBookService(widget.session, widget.setup);
  final _pricingWanted = <(String, String)>{};
  final _pricingForce = <(String, String)>{};
  bool _pricingSyncing = false;
  final _pricingErrors = <(String, String), String>{};
  final _pricingCounts = <(String, String), int>{};
  final _pricingProgress = <(String, String), OfflineSyncProgress>{};
  final _quoteErrors = <String, String>{};
  (String, String)? _pricingActive;

  String _diagnosticError(Object error) {
    if (error is DioException && error.response?.statusCode == 404) {
      return 'HTTP 404 · API or resource not found. Check the Server Script API Method and Enabled setting.';
    }
    return error is DioException || error is FormatException
        ? LivePaymentService.describe(error) : error.toString();
  }

  Future<void> _restoreInitialPrices() async {
    final scopes = <(String, String)>{
      (_customer.code, _primaryCurrency), ('Walk In USD', 'USD'), ('Walk In KHR', 'KHR'),
    };
    for (final scope in scopes) {
      if (!mounted) return;
      await _restoreLocalPrice(scope.$1, scope.$2);
    }
  }

  Future<void> _restoreLocalPrice(String customer, String currency) async {
    if (customer.isEmpty || !LiveExchange.supports(currency)) return;
    final restored = await _offlinePrices.restore(customer, currency);
    if (!mounted || restored == null) return;
    setState(() {});
    if (_serverOffline && !_busy && _cart.isNotEmpty) {
      _schedulePreview(immediate: true);
    }
  }

  void _queueOfflinePricing({bool includePresets = false, bool force = false}) {
    if (!mounted) return;
    if (_connectionStatus != 'Online') {
      unawaited(_restoreLocalPrice(_customer.code, _primaryCurrency));
      return;
    }
    void add(String customer, String currency) {
      if (customer.isNotEmpty && LiveExchange.supports(currency) &&
          _pricingActive != (customer, currency) &&
          (force || _offlinePrices.book(customer, currency) == null)) {
        _pricingWanted.add((customer, currency));
        if (force) _pricingForce.add((customer, currency));
      }
    }
    add(_customer.code, _primaryCurrency);
    if (includePresets) {
      add('Walk In USD', 'USD');
      add('Walk In KHR', 'KHR');
    }
    if (!_pricingSyncing && _pricingWanted.isNotEmpty) unawaited(_syncOfflinePricing());
  }

  Future<void> _syncOfflinePricing() async {
    if (_pricingSyncing || !mounted || _connectionStatus != 'Online') return;
    setState(() => _pricingSyncing = true);
    try {
      while (mounted && _connectionStatus == 'Online' && _pricingWanted.isNotEmpty) {
        final next = _pricingWanted.first;
        _pricingWanted.remove(next);
        final forceRefresh = _pricingForce.remove(next);
        setState(() {
          _pricingActive = next;
          _pricingCounts[next] = 0;
          _pricingProgress.remove(next);
          _pricingErrors.remove(next);
        });
        try {
          final count = await _offlinePrices.sync(next.$1, next.$2,
            forceRefresh: forceRefresh,
            continueSync: () => mounted && _connectionStatus == 'Online',
            onProgress: (count) {
              if (mounted) setState(() => _pricingCounts[next] = count);
            },
            onScanProgress: (progress) {
              if (mounted) setState(() => _pricingProgress[next] = progress);
            });
          if (mounted && count > 0 && _cart.isNotEmpty &&
              next == (_customer.code, _primaryCurrency)) {
            final items = _offlineItems;
            final key = _offlineCheckout.key(next.$1, next.$2, items);
            final exact = _offlineCheckout.cached(key);
            if (exact != null && await _offlinePrices.rejectIfDifferent(
                next.$1, next.$2, key, items, exact)) {
              if (mounted) {
                _pricingWanted.add(next);
                _pricingErrors[next] = 'Bulk price differs from ERPNext; switching to verified sync.';
              }
            }
          }
          if (mounted) {
            setState(() {
              if (count == 0) {
                _pricingErrors[next] = 'Sync interrupted. Verified checkpoint will resume when online if available.';
                _pricingWanted.add(next);
              } else {
                _pricingCounts[next] = count;
              }
            });
          }
        } catch (error) {
          if (mounted) setState(() => _pricingErrors[next] = _diagnosticError(error));
          debugPrint('Offline pricing ${next.$1}: $error');
          if (error is DioException && (error.type == DioExceptionType.connectionError ||
              error.type == DioExceptionType.connectionTimeout ||
              error.type == DioExceptionType.receiveTimeout ||
              error.type == DioExceptionType.sendTimeout)) {
            _pricingWanted.add(next);
            break;
          }
        } finally {
          if (mounted) setState(() => _pricingActive = null);
        }
      }
    } finally {
      if (mounted) setState(() => _pricingSyncing = false);
    }
  }
  List<Map<String, dynamic>> _offlineRows = [];
  bool _offlineQueueReady = false;
  bool _offlineSyncing = false;
  bool _offlineAutoAttempted = false;
  bool _offlineSaveUncertain = false;

  String get _offlineItems => jsonEncode(_cart.map((row) => {
    'item_code': row.item.code, 'uom': row.item.uom, 'qty': row.qty,
  }).toList());
  OfflineQuote? _quoteFor(String customer, String currency) {
    if (_cart.isEmpty) return null;
    final items = _offlineItems;
    final key = _offlineCheckout.key(customer, currency, items);
    return _offlineCheckout.cached(key) ??
        _offlinePrices.book(customer, currency)?.quote(key, items, DateTime.now());
  }

  OfflineQuote? get _offlineQuote => _quoteFor(_customer.code, _primaryCurrency);

  Future<void> _prepareOfflineQuote(int revision) async {
    if (_cart.isEmpty || _customer.code.trim().isEmpty) return;
    final customer = _customer.code;
    final currency = _primaryCurrency;
    final items = _offlineItems;
    final key = _offlineCheckout.key(customer, currency, items);
    try {
      final exact = await _offlineCheckout.prepare(customer, currency, items);
      if (await _offlinePrices.rejectIfDifferent(customer, currency, key, items, exact)) {
        _pricingErrors[(customer, currency)] = 'Bulk price differs from ERPNext; switching to verified sync.';
        if (mounted && _connectionStatus == 'Online') _queueOfflinePricing();
      }
      _quoteErrors.remove(key);
      if (!mounted || revision != _previewRevision) return;
      if (_serverOffline) {
        _applyOfflinePreview();
      } else {
        setState(() {});
      }
    } catch (error) {
      // The optional offline API must never block normal online checkout.
      if (mounted) {
        setState(() {
          if (_quoteErrors.length >= 100) _quoteErrors.remove(_quoteErrors.keys.first);
          _quoteErrors[key] = _diagnosticError(error);
        });
      }
      debugPrint('Offline quote preparation: ${LivePaymentService.describe(error)}');
    }
  }

  String _offlineCartIssue() {
    if (_cart.isEmpty) return 'Scan an item to check pricing';
    final customer = _customer.code;
    final currency = _primaryCurrency;
    final key = _offlineCheckout.key(customer, currency, _offlineItems);
    if (_offlineCheckout.cached(key) != null) return 'Exact cart quote ready';
    final book = _offlinePrices.cachedBook(customer, currency);
    if (book == null) {
      final scope = (customer, currency);
      if (_pricingActive == scope || _pricingWanted.contains(scope)) {
        return 'Customer prices are still syncing';
      }
      return _pricingErrors.containsKey(scope)
          ? 'Customer price sync failed' : 'Customer price book not prepared';
    }
    final result = book.evaluate(key, _offlineItems, DateTime.now());
    return result.issue ?? 'Cart price ready';
  }

  Future<void> _restoreReceiptConfig() async {
    try {
      final data = await _offlineCheckout.store.readReceiptConfig();
      if (mounted && _receiptConfig == null && data != null &&
          OfflineReceiptConfig.validFor(data, widget.setup)) {
        setState(() => _receiptConfig = OfflineReceiptConfig(Map.unmodifiable(data)));
      }
    } catch (error) {
      if (mounted && _receiptConfig == null) setState(() => _receiptConfigError = _diagnosticError(error));
    }
  }

  Future<void> _syncReceiptConfig() async {
    if (!mounted || _receiptConfigSyncing || _connectionStatus != 'Online') return;
    setState(() => _receiptConfigSyncing = true);
    try {
      final config = await OfflineReceiptConfig.fetch(widget.session, widget.setup);
      await _offlineCheckout.store.saveReceiptConfig(config.data);
      if (mounted) {
        setState(() {
          _receiptConfig = config;
          _receiptConfigError = null;
        });
      }
    } catch (error) {
      if (mounted) setState(() => _receiptConfigError = _diagnosticError(error));
    } finally {
      if (mounted) setState(() => _receiptConfigSyncing = false);
    }
  }

  List<OfflineDataCheck> _offlineDataChecks() {
    final ready = OfflineDataStatus.ready;
    final missing = OfflineDataStatus.missing;
    final warning = OfflineDataStatus.warning;
    final syncing = OfflineDataStatus.syncing;
    final setup = widget.setup;
    final now = DateTime.now();
    String date(DateTime? value) => value == null ? 'Never' :
        DateFormat('dd/MM/yyyy HH:mm').format(value.toLocal());
    final customer = _customer.code;
    final currency = _primaryCurrency;
    final exactKey = _offlineCheckout.key(customer, currency, _offlineItems);
    final exact = _cart.isEmpty ? null : _offlineCheckout.cached(exactKey);
    final book = _offlinePrices.book(customer, currency);
    final quote = _offlineQuote;
    final itemsReady = _catalog.local.ready && _catalog.local.cachedCount > 0;
    final customersReady = _customerService.cacheReady && _customerService.cachedCount > 0;
    final snapshotRows = quote?.snapshot['items'];
    final freeSummary = snapshotRows is List && snapshotRows.length > _cart.length
        ? snapshotRows.skip(_cart.length).whereType<Map>()
            .map((row) => '${row['item_code']} × ${row['qty']} ${row['uom']} FOC').join(', ')
        : 'No free rows in verified snapshot';
    final checks = <OfflineDataCheck>[
      OfflineDataCheck('Offline cart calculation',
        _cart.isEmpty ? 'Scan an item to check calculation'
          : quote != null ? 'Ready · ${quote.currency} ${quote.total}\n'
              'Source: ${exact != null ? "Exact online cart quote" : "Local price book"}\n$freeSummary'
          : '${_offlineCartIssue()}'
            '${_pricingErrors[(customer, currency)] == null ? '' : '\nPrice sync error: ${_pricingErrors[(customer, currency)]}'}',
        _cart.isEmpty ? warning : quote != null ? ready : missing),
      OfflineDataCheck('ERPNext connection', _testOffline ? 'Offline (Test mode)' : _connectionStatus,
        _connectionStatus == 'Online' ? ready : warning),
      OfflineDataCheck('POS Profile / Open Shift',
        '${setup.profile} · ${setup.openingEntry ?? 'No open shift'}',
        setup.openingEntry == null ? missing : ready),
      OfflineDataCheck('Item & barcode cache', <String>[
        '${_catalog.local.cachedCount} cached items · expires: ${date(_catalog.local.validUntil)}',
        if (_syncing) _catalogProgress?.label ?? 'Waiting for first catalog response…',
        if (!_syncing && _catalogSyncError == null && itemsReady) '100% complete',
        if (_receiptConfig?.data['print_format'] == 'POS Slip - KHR Khmer and USD')
          _catalog.local.receiptNamesCached
              ? 'Khmer receipt names: API field cached'
              : 'Khmer receipt names: refresh with Sync items while online',
        if (_catalogSyncError != null) ...[
          'Last error: $_catalogSyncError',
          if (_catalogProgress != null) 'Last progress: ${_catalogProgress!.label}',
        ],
      ].join('\n'), _syncing ? syncing : itemsReady ? ready : missing,
        showProgress: _syncing || (itemsReady && _catalogSyncError == null),
        progress: _syncing ? _catalogProgress?.fraction : itemsReady ? 1.0 : null),
      OfflineDataCheck('Customer cache',
        '${_customerService.cachedCount} customers · last saved: ${date(_customerService.cachedAt)}'
        '${_customerSyncError == null ? '' : '\nLast error: $_customerSyncError'}',
        _customerSyncing ? syncing : customersReady ? ready : missing),
      OfflineDataCheck('Selected customer',
        '${_customer.name} · $customer · $currency'
        '\n${_customerService.hasCachedCustomer(customer) ? 'Available in customer cache' : 'Not available in a valid customer cache'}',
        _customerService.hasCachedCustomer(customer) ? ready : warning),
      OfflineDataCheck('USD/KHR display exchange rate',
        _exchange == null ? (_exchangeError ?? 'Not loaded') : '1 USD = ${_exchange!.usdToKhr} KHR',
        _exchangeLoading ? syncing : _exchange != null ? ready : missing),
    ];

    final receiptConfig = _receiptConfig?.data;
    checks.add(OfflineDataCheck('Receipt print configuration',
      <String>[
        if (receiptConfig == null) 'Not synced · local default receipt remains available'
        else ...[
          'ERPNext format: ${receiptConfig['print_format']}',
          'Format revision: ${receiptConfig['format_revision']?.toString().isNotEmpty == true ? receiptConfig['format_revision'] : 'Standard / not reported'}',
          'Synced: ${date(DateTime.tryParse(receiptConfig['synced_at'].toString()))}',
          'Local renderer: BCN thermal v1 (not ERPNext Jinja)',
          if (receiptConfig['logo_base64'] != null) 'Company logo cached',
          if (receiptConfig['logo_warning'] != null) receiptConfig['logo_warning'].toString(),
        ],
        if (_receiptConfigError != null) 'Last error: $_receiptConfigError',
      ].join('\\n'),
      _receiptConfigSyncing ? syncing : receiptConfig == null ? missing :
        _receiptConfigError != null || receiptConfig['logo_warning'] != null ? warning : ready));

    final scopes = <(String, String)>{(customer, currency), ('Walk In USD', 'USD'), ('Walk In KHR', 'KHR')};
    for (final scope in scopes) {
      final cached = _offlinePrices.cachedBook(scope.$1, scope.$2);
      final active = _pricingActive == scope;
      final waiting = _pricingWanted.contains(scope);
      final queued = waiting && _connectionStatus == 'Online';
      final isReady = cached?.validAt(now) == true;
      final error = _pricingErrors[scope];
      final count = cached?.prices.length ?? _pricingCounts[scope] ?? 0;
      final progress = _pricingProgress[scope];
      final detail = <String>[
        if (active) ...[
          progress?.label ?? 'Waiting for first price response…',
          '$count eligible prices received',
        ],
        if (waiting && !active) queued ? 'Waiting for price sync' : 'Waiting for online connection',
        if (cached != null) ...[
          'Price List: ${cached.priceList.isEmpty ? 'Not reported' : cached.priceList}',
          'Pricing mode: ${cached.policy['price_sync_mode'] ?? 'verified_v1'}',
          '$count eligible item/UOM prices · synced: ${date(cached.receivedAt)}',
          if (cached.policy['excluded_promotion_items'] is List &&
              (cached.policy['excluded_promotion_items'] as List).isNotEmpty)
            'Promotion items: ${(cached.policy['excluded_promotion_items'] as List).join(', ')}',
          if (cached.policy['promotion_diagnostics'] is Map)
            for (final entry in (cached.policy['promotion_diagnostics'] as Map).entries)
              '${entry.key}: ${entry.value}',
          if (cached.policy['excluded_promotion_items'] is List &&
              (cached.policy['excluded_promotion_items'] as List).isNotEmpty &&
              cached.policy['promotion_diagnostics'] == null)
            'Promotion rule data not prepared. Update server script and refresh prices.',
          if (isReady) '100% complete',
          if (isReady && _offlinePrices.loadedFromDisk(scope.$1, scope.$2))
            'Restored from local storage · no download needed',
          if (!isReady) 'Expired: reconnect and sync prices',
        ] else if (!active && !queued)
          '$count received · no complete price book in this session',
        if (error != null) ...[
          'Last error: $error',
          if (progress != null) 'Last progress: ${progress.label}',
        ],
      ].join('\n');
      checks.add(OfflineDataCheck('Price book · ${scope.$1} (${scope.$2})', detail,
        active ? syncing : waiting ? OfflineDataStatus.waiting : isReady ? ready : missing,
        showProgress: active || isReady,
        progress: active ? progress?.fraction : isReady ? 1.0 : null));
    }
    checks.add(OfflineDataCheck('Exact online cart quote',
      _cart.isEmpty ? 'No cart to verify' : exact != null
        ? 'Verified · ${exact.currency} ${exact.total}'
        : _quoteErrors[exactKey] ?? 'Not prepared or expired (30 minutes / server date).',
      exact != null ? ready : warning));

    if (_cart.isNotEmpty && book != null && exact != null) {
      final local = book.evaluate(exactKey, _offlineItems, now);
      final candidate = local.quote;
      if (candidate == null) {
        checks.add(OfflineDataCheck('ERPNext / local comparison',
          local.issue ?? 'Local calculation unavailable', warning));
      } else {
        final matches = OfflinePriceBook.sameSnapshot(candidate.snapshot, exact.snapshot);
        checks.add(OfflineDataCheck('ERPNext / local comparison',
          'Online: ${exact.currency} ${exact.total} · Local: ${candidate.currency} ${candidate.total}'
          '\n${matches ? 'Price and tax snapshot matched' : 'Snapshot differs; use verified online quote'}',
          matches ? ready : missing));
      }
    }

    final policy = book?.policy;
    final rate = quote?.rate.toString() ?? policy?['usd_to_khr']?.toString();
    checks.add(OfflineDataCheck('Verified checkout exchange rate',
      rate == null ? 'No valid price book or exact quote' : '1 USD = $rate KHR',
      rate == null ? missing : ready));
    final rawModes = policy?['modes'];
    final rawDetails = policy?['mode_details'];
    final modes = quote?.modes ?? (rawModes is List
        ? List<String>.from(rawModes) : <String>[]);
    final modeDetails = quote?.modeDetails ?? (rawDetails is Map
        ? Map<String, dynamic>.from(rawDetails) : <String, dynamic>{});
    checks.add(OfflineDataCheck('Cash mode & payment account · $currency',
      modes.isEmpty ? 'No verified cash payment mode' : modes.map((mode) {
        final info = modeDetails[mode];
        return '$mode · ${info is Map ? info['account'] ?? 'Missing account' : 'Missing account'}';
      }).join('\n'), modes.isEmpty ? missing : ready));
    final taxes = quote?.snapshot['taxes'] ?? policy?['taxes'];
    checks.add(OfflineDataCheck('Tax configuration',
      taxes is! List ? 'No verified tax configuration'
        : taxes.isEmpty ? 'Verified · no taxes'
        : taxes.whereType<Map>().map((tax) =>
          '${tax['account_head']} · ${tax['rate']}% · ${tax['charge_type']}').join('\n'),
      taxes is List ? ready : missing));

    if (_cart.isNotEmpty) {
      for (final row in _cart) {
        final item = row.item;
        final preparedRate = book?.prices[(item.code, item.uom)];
        final quoteLines = quote?.snapshot['items'];
        Map? exactLine;
        if (quoteLines is List) {
          for (final line in quoteLines.whereType<Map>()) {
            if (line['item_code'] == item.code && line['uom'] == item.uom) {
              exactLine = line;
              break;
            }
          }
        }
        final price = exactLine?['rate']?.toString() ?? preparedRate?.toString();
        checks.add(OfflineDataCheck('Cart item · ${item.code} · ${item.uom}',
          '${item.name} · Qty ${row.qty}\n${price == null
            ? book?.requiresPromotionQuote(item.code) == true
              ? 'Promotion item: prepare an exact online cart quote.'
              : 'Missing prepared price for $customer ($currency). Check Item Price, UOM, validity dates and eligibility.'
            : '$currency $price per ${item.uom}'}',
          price == null ? missing : ready));
      }
    }
    checks.add(OfflineDataCheck('Local payment storage',
      _offlineSaveUncertain ? 'Previous offline save is unverified. Do not collect cash again.'
        : _hasPendingPayment ? 'Resolve the previous online payment first'
        : _offlineQueueReady ? '${_offlineRows.length} paid sales awaiting sync'
        : 'Unable to verify local outbox',
      _offlineQueueReady && !_offlineSaveUncertain && !_hasPendingPayment ? ready : missing));
    if (!_offlineRecallAllowed) {
      checks.add(OfflineDataCheck('Recalled sale', 'Online status verification required before offline payment.', missing));
    }
    return checks;
  }

  bool get _canSyncOfflineData => mounted && !_busy && _connectionStatus == 'Online' &&
      !_pricingSyncing && !_customerSyncing && !_syncing && !_exchangeLoading && !_receiptConfigSyncing;

  void _syncOfflineData() {
    if (!_canSyncOfflineData) return;
    unawaited(_syncCatalog());
    unawaited(_syncCustomers(force: true));
    unawaited(_syncReceiptConfig());
    unawaited(_loadExchange());
    _queueOfflinePricing(includePresets: true);
    if (_cart.isNotEmpty) unawaited(_prepareOfflineQuote(_previewRevision));
  }

  Future<void> _refreshOfflinePromotions() async {
    if (!_canSyncOfflineData) return;
    final scopes = <(String, String)>{
      (_customer.code, _primaryCurrency), ('Walk In USD', 'USD'), ('Walk In KHR', 'KHR'),
    };
    setState(() => _pricingSyncing = true);
    try {
      for (final scope in scopes) {
        if (!mounted || _connectionStatus != 'Online') break;
        if (_offlinePrices.book(scope.$1, scope.$2) == null) continue;
        setState(() {
          _pricingActive = scope;
          _pricingErrors.remove(scope);
        });
        try {
          await _offlinePrices.refreshPromotions(scope.$1, scope.$2,
            continueSync: () => mounted && _connectionStatus == 'Online');
        } catch (error) {
          if (mounted) setState(() => _pricingErrors[scope] = _diagnosticError(error));
        }
      }
    } finally {
      if (mounted) {
        setState(() {
          _pricingActive = null;
          _pricingSyncing = false;
        });
      }
    }
  }

  Future<void> _showOfflineData() async {
    if (_busy || !mounted) return;
    await showDialog<void>(context: context, builder: (_) => OfflineDataDialog(
      readChecks: _offlineDataChecks, canSync: () => _canSyncOfflineData,
      onSync: _syncOfflineData,
      onRefreshPrices: () => _queueOfflinePricing(includePresets: true, force: true),
      onRefreshPromotions: () => unawaited(_refreshOfflinePromotions()),
      isTestOffline: () => _testOffline,
      canToggleTestOffline: () => _canToggleTestOffline,
      onToggleTestOffline: _toggleTestOffline,
    ));
    if (mounted) _restoreScanFocus();
  }

  void _applyOfflinePreview() {
    if (!mounted) return;
    final quote = _offlineQuote;
    setState(() {
      _previewLoading = false;
      _comparisonLoading = false;
      _preview = null;
      _secondaryPreview = null;
      _previewError = 'Offline · ${_offlineCartIssue()} (Offline Data)';
      if (quote != null) {
        final data = quote.snapshot;
        final subtotal = Decimal.parse(data['subtotal'].toString());
        final discount = Decimal.parse(data['discount'].toString());
        final grand = Decimal.parse(data['grand_total'].toString());
        _preview = (subtotal: subtotal, discount: discount,
          tax: grand - subtotal + discount, total: quote.total);
        for (final raw in (data['items'] as List).take(_cart.length)) {
          final row = raw as Map;
          _rates[(_customerKey(_customer.code), quote.currency,
            row['item_code'].toString(), row['uom'].toString())] =
              Decimal.parse(row['rate'].toString());
        }
        _previewError = null;
      }
      final otherCustomer = _comparisonCustomer;
      final other = _secondaryCurrency;
      if (otherCustomer != null && other != null) {
        final comparison = _quoteFor(otherCustomer, other);
        if (comparison != null) {
          final data = comparison.snapshot;
          final subtotal = Decimal.parse(data['subtotal'].toString());
          final discount = Decimal.parse(data['discount'].toString());
          final grand = Decimal.parse(data['grand_total'].toString());
          _secondaryPreview = (subtotal: subtotal, discount: discount,
            tax: grand - subtotal + discount, total: comparison.total);
          for (final raw in (data['items'] as List).take(_cart.length)) {
            final row = raw as Map;
            _rates[(_customerKey(otherCustomer), other,
              row['item_code'].toString(), row['uom'].toString())] =
                Decimal.parse(row['rate'].toString());
          }
        }
      }
    });
  }

  Future<void> _refreshOfflineQueue() async {
    try {
      final rows = await _offlineCheckout.store.pending();
      // Restore F10 for the latest local receipt in this shift, including
      // synced sales. Never auto-print it again on startup or reconnect.
      Map<String, dynamic>? latest;
      if (_lastReceipt == null) {
        try {
          final row = await _offlineCheckout.store.latestForShift();
          if (row != null) {
            latest = _localReceipt(Map<String, dynamic>.from(
                jsonDecode(row['payload'] as String) as Map), row: row);
          }
        } catch (error) {
          debugPrint('Restore local receipt: $error');
        }
      }
      if (mounted) {
        setState(() {
          _offlineRows = rows;
          _offlineQueueReady = true;
          _lastReceipt ??= latest;
        });
      }
    } catch (error) {
      if (mounted) setState(() => _offlineQueueReady = false);
      debugPrint('Offline sale storage: $error');
    }
  }

  Future<void> _syncOfflineSales() async {
    if (_offlineSyncing || _busy || _connectionStatus != 'Online' ||
        _hasPendingPayment || _paymentChecking || _offlineSaveUncertain) {
      return;
    }
    setState(() => _offlineSyncing = true);
    try {
      await _offlineCheckout.sync(shouldContinue: () =>
        mounted && _connectionStatus == 'Online');
    } catch (error) {
      if (mounted) _showSearchError('Offline sync stopped: ${LivePaymentService.describe(error)}');
    } finally {
      await _refreshOfflineQueue();
      if (mounted) setState(() => _offlineSyncing = false);
    }
  }

  Future<void> _copyOfflineSaleDetails(Map<String, dynamic> row) async {
    try {
      final payload = Map<String, dynamic>.from(jsonDecode(row['payload'] as String) as Map);
      Object? decodeField(String name) {
        final value = payload[name];
        return value is String ? jsonDecode(value) : value;
      }
      final detail = <String, dynamic>{
        'request_id': row['request_id'],
        'opening_entry': row['opening_entry'],
        'status': row['status'],
        'last_error': row['last_error'],
        'customer': payload['customer'],
        'posting_date': payload['posting_date'],
        'posting_time': payload['posting_time'],
        'expected_currency': payload['expected_currency'],
        'expected_total': payload['expected_total'],
        'expected_rate': payload['expected_rate'],
        'expected_snapshot': decodeField('expected_snapshot'),
        'items': decodeField('items'),
        'tenders': decodeField('tenders'),
        'change_currency': payload['change_currency'],
        'change_amount': payload['change_amount'],
      };
      await Clipboard.setData(ClipboardData(text: const JsonEncoder.withIndent('  ').convert(detail)));
      if (mounted) _showSearchError('Offline sale details copied.');
    } catch (_) {
      if (mounted) _showSearchError('Unable to read saved sale details. Do not clear local data.');
    }
  }

  Future<void> _showOfflineSales() async {
    await _refreshOfflineQueue();
    if (!mounted) return;
    await showDialog<void>(context: context, builder: (context) => AlertDialog(
      title: const Text('Offline Sales'),
      content: SizedBox(width: 600, child: _offlineRows.isEmpty
        ? Text(_offlineQueueReady ? 'No pending offline sales.' : 'Unable to verify local sales.')
        : ListView(shrinkWrap: true, children: [
            for (final row in _offlineRows) ListTile(
              title: Text('${row['request_id']}'),
              subtitle: Text('${row['status']} · ${row['created_at']}\n${row['last_error'] ?? ''}'),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(tooltip: 'Reprint local receipt',
                  onPressed: () => _reprintOfflineRow(row),
                  icon: const Icon(Icons.print_outlined)),
                IconButton(tooltip: 'Copy saved sale details',
                  onPressed: () => _copyOfflineSaleDetails(row),
                  icon: const Icon(Icons.copy)),
              ]),
            ),
          ])),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
        FilledButton(onPressed: _connectionStatus != 'Online' || _offlineSyncing ||
            _busy || _hasPendingPayment || _paymentChecking || _offlineSaveUncertain
          ? null : () { Navigator.pop(context); unawaited(_syncOfflineSales()); },
          child: const Text('Sync Now')),
      ],
    ));
  }

  bool get _canPay => !_busy && !_paymentChecking && !_offlineSyncing &&
      !_offlineSaveUncertain &&
      (_connectionStatus == 'Online' && _hasPendingPayment ||
       !_closeRequired && _offlineQueueReady && !_hasPendingPayment && _holdsReady && _cart.isNotEmpty &&
        _customer.code.trim().isNotEmpty && widget.setup.openingEntry != null &&
        widget.setup.payments.isNotEmpty &&
        (_serverOffline
          ? _offlineRecallAllowed && _offlineQuote != null && !_previewLoading
          : _connectionStatus == 'Online' && _offlineRows.isEmpty &&
              !_previewLoading && _previewError == null && _preview != null));

  Future<void> _openOfflinePayment() async {
    final quote = _offlineQuote;
    if (quote == null || !_canPay || !_serverOffline) return;
    final customer = _customer.code;
    final items = _offlineItems;
    final heldId = _recalledId;
    final id = heldId ?? const Uuid().v4();
    setState(() => _busy = true);
    try {
      if (await _offlineCheckout.store.hasRequest(id)) {
        throw const FormatException('This sale is already paid locally.');
      }
      if (!mounted) return;
      final tender = await showDialog<Map<String, dynamic>>(
        context: context, barrierDismissible: false,
        builder: (_) => LivePaymentDialog(
          customer: customer, currency: quote.currency, customerCurrency: quote.currency,
          total: quote.total, modes: quote.modes, modeDetails: quote.modeDetails,
          exchange: LiveExchange(quote.rate), offline: true,
        ),
      );
      if (!mounted || tender == null) return;
      if (_connectionStatus != 'Offline' && _connectionStatus != 'Online') {
        throw const FormatException('Session unavailable. Do not accept cash.');
      }
      var payload = _offlineCheckout.payload(id: id, quote: quote,
        customer: customer, items: items, tender: tender);
      // Only descriptive labels are added; payment amounts remain those of
      // the verified snapshot. This metadata stays on this device.
      final itemNames = <String, String>{for (final line in _cart) line.item.code: line.item.name};
      final khmerNames = <String, String>{
        for (final line in _cart)
          if (line.item.khmerName.trim().isNotEmpty) line.item.code: line.item.khmerName,
      };
      // Snapshot rows can include free promotional items absent from the cart.
      final receiptItems = quote.snapshot['items'];
      if (receiptItems is List) {
        for (final raw in receiptItems.whereType<Map>()) {
          final code = raw['item_code']?.toString() ?? '';
          if (code.isEmpty) continue;
          try {
            final cached = _catalog.local.lookupReceiptName(code);
            if (cached == null) continue;
            final name = cached['name']?.toString() ?? '';
            final translated = cached['name_km']?.toString() ?? '';
            final savedName = itemNames[code];
            if (name.isEmpty || (savedName != null && savedName != name)) continue;
            itemNames.putIfAbsent(code, () => name);
            if (translated.trim().isNotEmpty) khmerNames[code] = translated;
          } catch (_) {
            // A missing descriptive name must never block durable cash checkout.
          }
        }
      }
      if (kDebugMode && _receiptConfig?.data['print_format'] == 'POS Slip - KHR Khmer and USD') {
        debugPrint('POS_RECEIPT Khmer cache=${_catalog.local.receiptNamesCached} names=${khmerNames.length}/${itemNames.length}');
      }
      payload['local_receipt'] = {
        'company': widget.setup.company,
        'customer_name': _customer.name,
        'cashier': widget.session.fullName,
        if (_receiptConfig != null) 'receipt_config': _receiptConfig!.data,
        'item_names': itemNames,
        'item_names_km': khmerNames,
      };
      try {
        await _offlineCheckout.store.enqueue(payload);
      } catch (_) {
        // A disk error after commit can leave an accepted local sale.
        // Do not offer a new payment until this request is verified.
        try {
          final rows = await _offlineCheckout.store.pending();
          final saved = rows.where((row) => row['request_id'] == id);
          if (saved.length != 1) rethrow;
          payload = Map<String, dynamic>.from(
              jsonDecode(saved.single['payload'] as String) as Map);
        } catch (_) {
          if (mounted) setState(() => _offlineSaveUncertain = true);
          throw const FormatException('Local payment save uncertain. Do not collect cash again; contact administrator.');
        }
      }
      if (!mounted) return;
      final receipt = _localReceipt(payload);
      setState(() {
        _cart.clear(); _selected = -1; _page = 0;
        _query.clear(); _clearSuggestions(); _lastReceipt = receipt;
        _offlineAutoAttempted = false;
      });
      _schedulePreview();
      if (heldId != null) {
        try {
          await _removeHeldSale(heldId);
        } catch (error) {
          // The durable request ID prevents another payment even if cleanup
          // fails, and startup will hide that paid hold.
          debugPrint('Paid offline hold cleanup: $error');
          if (mounted) _showSearchError('Paid hold could not be removed; it cannot be recalled.');
        }
      }
      await _refreshOfflineQueue();
      if (!mounted) return;
      _recalledId = null;
      // Print only after the durable save and cart reset. A failed printer
      // must never convert an accepted payment into a payment failure.
      final firstPrint = _autoPrintReceipt(receipt);
      await showDialog<void>(context: context, barrierDismissible: false, builder: (context) =>
        AlertDialog(title: const Text('Offline payment saved'),
          content: Text('Amount paid · ${_money(quote.total, quote.currency)}\n'
              'Pending ERPNext sync\nRequest: $id\n'
              'Local receipt available. Use F10 to reprint.'),
          actions: [FilledButton(onPressed: () => Navigator.pop(context),
            child: const Text('OK'))]));
      final failure = await firstPrint;
      if (failure != null && mounted) {
        await _printWithRetry({...receipt, 'copy': true}, initialFailure: failure);
      }
    } catch (error) {
      if (mounted) _showSearchError(LivePaymentService.describe(error));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _restoreScanFocus();
      }
    }
  }

  Future<void> _finishPayment(Map<String, dynamic> receipt, {required bool clearCart, required Map<String, dynamic> payload}) async {
    if (!mounted) return;
    setState(() {
      _lastReceipt = receipt;
      if (clearCart) {
        _cart.clear();
        _selected = -1;
        _page = 0;
        _query.clear();
        _clearSuggestions();
      }
    });
    if (clearCart) {
      _schedulePreview();
    }
    final paidId = receipt['request_id'];
    if (paidId is String && _holdsReady && _held.any((sale) => sale.id == paidId)) {
      try {
        await _removeHeldSale(paidId);
      } catch (error) {
        _showSearchError('Paid sale retained locally; recall will check server status.');
      }
    }
    if (clearCart) _recalledId = null;
    if (!mounted) return;
    final currency = receipt['currency']?.toString() ?? widget.setup.currency;
    final payable = Decimal.tryParse(payload['expected_total']?.toString() ?? '') ??
        Decimal.tryParse(receipt['grand_total']?.toString() ?? '');
    final rate = Decimal.tryParse(payload['expected_rate']?.toString() ?? '');
    final exchange = rate != null && rate > Decimal.zero ? LiveExchange(rate) : null;
    final other = currency == 'USD' ? 'KHR' : currency == 'KHR' ? 'USD' : null;
    final secondary = other == null || payable == null ? null :
        exchange?.convert(payable, currency, other);
    final change = Decimal.tryParse(payload['change_amount']?.toString() ?? '');
    // Start the receipt job immediately; do not wait for the success dialog.
    // Capture errors so a print failure can never be treated as a payment failure.
    final firstPrint = _autoPrintReceipt(receipt);
    await showPaymentNotice(context, notice: PaymentNotice.success,
      invoice: receipt['name']?.toString(),
      amount: payable == null ? null : _noticeMoney(payable, currency),
      secondaryAmount: secondary == null || other == null ? null : _noticeMoney(secondary, other),
      change: change == null ? null : _noticeMoney(change, payload['change_currency']?.toString() ?? currency),
    );
    if (!mounted) return;
    try {
      final failure = await firstPrint;
      if (failure != null && mounted) {
        await _printWithRetry(receipt, initialFailure: failure);
      }
    } catch (error) {
      if (mounted) _showSearchError('Invoice submitted. Printer settings error: $error');
    }
  }

  String _noticeMoney(Decimal value, String currency) => NumberFormat.currency(
    locale: 'en_US', name: currency, symbol: _symbol(currency), decimalDigits: 2,
  ).format(double.parse(value.toString()));

  Future<String?> _autoPrintReceipt(Map<String, dynamic> receipt) async {
    try {
      final settings = await ReceiptPrinterSettings.load();
      if (!settings.autoPrint) {
        if (receipt['offline_payload'] is Map) {
          try {
            await _archivedOfflineReceiptPdf(receipt, settings);
          } catch (error) {
            debugPrint('Offline PDF archive: $error');
            if (mounted) _showSearchError('Offline payment saved; receipt PDF archive failed. Use F10 to retry.');
          }
        }
        debugPrint('POS receipt: auto print disabled; use F10.');
        return null;
      }
      return await _attemptReceiptPrint(receipt);
    } catch (error) {
      return 'Printer settings: $error';
    }
  }

  Map<String, dynamic> _localReceipt(Map<String, dynamic> payload,
      {Map<String, dynamic>? row}) => {
    'name': payload['request_id'],
    'offline_payload': payload,
    if (row?['status'] == 'Synced' && row?['request_id'] == payload['request_id'])
      'linked_invoice': row?['invoice_name'],
  };

  String _offlineReceiptHistorySummary(Map<String, dynamic> row) {
    final status = row['status']?.toString() ?? 'Unknown';
    try {
      final payload = jsonDecode(row['payload'] as String) as Map;
      final local = payload['local_receipt'];
      final customer = local is Map ? local['customer_name'] ?? payload['customer'] : payload['customer'];
      final amount = _money(Decimal.parse(payload['expected_total'].toString()),
        payload['expected_currency'].toString());
      return '$status · $customer · $amount\n${payload['posting_date']} ${payload['posting_time']}';
    } catch (_) {
      return '$status · ${row['created_at']}';
    }
  }

  Future<void> _showOfflineReceiptHistory() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final rows = await _offlineCheckout.store.receiptHistory();
      if (!mounted) return;
      final selected = await showDialog<Map<String, dynamic>>(
        context: context, builder: (dialogContext) => AlertDialog(
          title: const Text('Offline Receipt History'),
          content: SizedBox(width: 600, child: rows.isEmpty
            ? const Text('No offline receipts in this shift.')
            : ListView(shrinkWrap: true, children: [
                const Padding(padding: EdgeInsets.only(bottom: 8),
                  child: Text('Latest 100 local receipts in this shift, including synced sales.')),
                for (final row in rows) ListTile(
                  title: Text(row['status'] == 'Synced' && row['invoice_name'] != null
                    ? row['invoice_name'].toString() : row['request_id'].toString()),
                  subtitle: Text(_offlineReceiptHistorySummary(row)),
                  trailing: IconButton(
                    tooltip: 'Reprint local receipt',
                    icon: const Icon(Icons.print_outlined),
                    onPressed: () => Navigator.pop(dialogContext, row),
                  ),
                ),
              ])),
          actions: [TextButton(onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'))],
        ));
      if (selected != null && mounted) {
        final payload = Map<String, dynamic>.from(
          jsonDecode(selected['payload'] as String) as Map);
        if (payload['request_id'] != selected['request_id']) {
          throw const FormatException('Saved receipt identity differs.');
        }
        await _printWithRetry({..._localReceipt(payload, row: selected), 'copy': true});
      }
    } catch (error) {
      if (mounted) _showSearchError('Receipt history unavailable: $error');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _restoreScanFocus();
      }
    }
  }

  Future<void> _reprintOfflineRow(Map<String, dynamic> row) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final payload = Map<String, dynamic>.from(
          jsonDecode(row['payload'] as String) as Map);
      if (payload['request_id'] != row['request_id']) {
        throw const FormatException('Saved receipt identity differs.');
      }
      await _printWithRetry({..._localReceipt(payload, row: row), 'copy': true});
    } catch (error) {
      if (mounted) _showSearchError('Receipt unavailable: $error');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _restoreScanFocus();
      }
    }
  }

  Future<Uint8List> _archivedOfflineReceiptPdf(Map<String, dynamic> receipt,
      ReceiptPrinterSettings settings) async {
    final payload = Map<String, dynamic>.from(receipt['offline_payload'] as Map);
    final id = payload['request_id'] as String;
    final copy = receipt['copy'] == true;
    final linked = receipt['linked_invoice']?.toString();
    final variant = copy ? 'copy:${linked ?? ''}' : 'original';
    final paper = settings.paper == 58 ? 58 : 80;
    final store = _offlineCheckout.store;
    final saved = await store.readReceiptPdf(id, paper, variant);
    if (saved != null) return saved;
    final bytes = await OfflineReceipt(payload, company: widget.setup.company,
      copy: copy, linkedInvoice: linked).buildPdf(settings);
    await store.saveReceiptPdf(id, paper, variant, bytes);
    return await store.readReceiptPdf(id, paper, variant) ?? bytes;
  }

  Future<String?> _attemptReceiptPrint(Map<String, dynamic> receipt) async {
    try {
      debugPrint('POS receipt: printing ${receipt['name']} format=${receipt['print_format']}');
      final payload = receipt['offline_payload'];
      bool accepted;
      if (payload is Map) {
        final settings = await ReceiptPrinterSettings.load();
        Uint8List bytes;
        try {
          bytes = await _archivedOfflineReceiptPdf(receipt, settings);
        } catch (error) {
          // The paid sale is durable. An archive failure must not stop
          // printing a fresh receipt from the same immutable snapshot.
          debugPrint('Receipt archive unavailable: $error');
          if (mounted) _showSearchError('PDF archive unavailable; printing from saved sale.');
          bytes = await OfflineReceipt(Map<String, dynamic>.from(payload),
            company: widget.setup.company, copy: receipt['copy'] == true,
            linkedInvoice: receipt['linked_invoice']?.toString()).buildPdf(settings);
        }
        accepted = await ReceiptPrinterService.printPdf(bytes,
          'Offline receipt ${receipt['name']}', settings, preserveWidth: true);
      } else {
        accepted = await _paymentService.printReceipt(receipt);
      }
      if (accepted) return null;
      return 'Printer did not accept the print job.';
    } catch (error) {
      debugPrint('POS receipt print: $error');
      return error.toString();
    }
  }

  Future<void> _printWithRetry(Map<String, dynamic> receipt, {String? initialFailure}) async {
    var failure = initialFailure ?? await _attemptReceiptPrint(receipt);
    while (failure != null) {
      if (!mounted) return;
      final retry = await showPaymentNotice(context, notice: PaymentNotice.printFailed,
        message: failure, invoice: receipt['name']?.toString(), action: 'Reprint');
      if (!retry || !mounted) return;
      failure = await _attemptReceiptPrint(receipt);
    }
  }

  Future<void> _reprintLast() async {
    final receipt = _lastReceipt;
    if (_busy || receipt == null) return;
    setState(() => _busy = true);
    try {
      var reprint = receipt;
      final payload = receipt['offline_payload'];
      if (payload is Map && payload['request_id'] is String) {
        // Refresh only the optional linked invoice number; keep the original
        // saved transaction amounts and allow local reprint if lookup fails.
        try {
          final row = await _offlineCheckout.store.receiptById(payload['request_id'] as String);
          if (row != null) {
            reprint = _localReceipt(Map<String, dynamic>.from(payload), row: row);
          }
        } catch (error) {
          debugPrint('Receipt sync reference lookup: $error');
        }
      }
      await _printWithRetry({...reprint, 'copy': true});
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _restoreScanFocus();
      }
    }
  }

  Future<void> _resolvePending(Map<String, dynamic> pending) async {
    var message = 'Awaiting confirmation';
    while (true) {
      if (!mounted) return;
      final check = await showPaymentNotice(context, notice: PaymentNotice.pending,
        message: message, action: 'Check Status');
      if (!check || !mounted) return;
      Map<String, dynamic> receipt;
      try {
        final status = await _paymentService.checkStatus(pending);
        if (!mounted) return;
        if (status['status'] == 'Missing') {
          final retry = await showPaymentNotice(context, notice: PaymentNotice.pending,
            message: 'Invoice not found. Retry the same request?', action: 'Retry');
          if (!retry || !mounted) return;
        } else if (status['status'] != 'Submitted') {
          message = 'Invoice requires ERPNext review.';
          continue;
        }
        receipt = await _paymentService.resume(pending, allowRetry: status['status'] == 'Missing');
      } catch (error) {
        message = LivePaymentService.describe(error);
        continue;
      }
      if (!mounted) return;
      final sameCart = _pendingCartId == pending['request_id'];
      await _finishPayment(receipt, clearCart: sameCart, payload: pending);
      return;
    }
  }

  Future<void> _openPayment() async {
    if (!_canPay) return;
    if (_serverOffline) {
      await _openOfflinePayment();
      return;
    }
    setState(() => _busy = true);
    Map<String, dynamic>? previousTender;
    try {
      while (mounted) {
        var confirmed = false;
        try {
          final pending = await _paymentService.pending();
          if (!mounted) return;
          if (pending != null) {
            await _resolvePending(pending);
            return;
          }
          final preview = _preview;
          if (preview == null || _cart.isEmpty || _previewLoading) return;
          final requestId = _recalledId ?? const Uuid().v4();
          if (_recalledId != null && await _offlineCheckout.store.hasRequest(requestId)) {
            throw const FormatException('This sale is already paid locally.');
          }
          if (!mounted) return;
          final items = jsonEncode(_cart.map((row) => {
            'item_code': row.item.code,
            'uom': row.item.uom,
            'qty': row.qty,
          }).toList());
          final basePayload = <String, dynamic>{
            'request_id': requestId,
            'mixed_cash_version': 1,
            'profile_split_version': 2,
            'pos_profile': widget.setup.profile,
            'opening_entry': widget.setup.openingEntry,
            'customer': _customer.code,
            'items': items,
          };
          final response = await widget.session.client.post<Map<String, dynamic>>(
            'api/method/bcn_pos_complete_payment',
            data: {...basePayload, 'action': 'quote'},
            options: Options(contentType: Headers.jsonContentType),
          );
          if (!mounted) return;
          final quote = response.data?['message'];
          if (quote is! Map || quote['status'] != 'Ready' || quote['request_id'] != requestId) {
            throw const FormatException('Invalid payment quote. Check the updated server script.');
          }
          final currency = quote['currency'].toString();
          final total = Decimal.parse(quote['payable'].toString());
          final rate = Decimal.parse(quote['usd_to_khr'].toString());
          final modes = quote['modes'];
          final modeDetails = quote['mode_details'];
          if (currency != _primaryCurrency || !LiveExchange.supports(currency) || total <= Decimal.zero ||
              rate <= Decimal.zero || modes is! List || modes.isEmpty || modeDetails is! Map) {
            throw const FormatException('Invalid currency or tender setup.');
          }
          final quoteExchange = LiveExchange(rate);
          // Persist the online-attempt guard BEFORE accepting tender.
          if (_recalledId != null) {
            await _setHoldRecallSafe(requestId, false);
            if (!mounted) return;
          }
          final tender = await showDialog<Map<String, dynamic>>(
            context: context,
            builder: (_) => LivePaymentDialog(
              customer: _customer.code,
              currency: currency,
              customerCurrency: currency,
              total: total,
              modes: modes.map((mode) => mode.toString()).toList(),
              modeDetails: Map<String, dynamic>.from(modeDetails),
              exchange: quoteExchange,
              previousTender: previousTender,
            ),
          );
          if (!mounted || tender == null) return;
          previousTender = tender;
          final nativeTenders = tender['tenders'] as Map;
          final details = Map<String, dynamic>.from(modeDetails);
          final mixed = nativeTenders.length > 1 || details[nativeTenders.keys.first]?['currency'] != currency;
          final dynamicPayment = tender['profile_split_version'] == 2;
          final changeMode = tender['change_mode']?.toString() ?? '';
          final change = MixedCashTender.n(tender['change_amount']);
          final selectedModes = dynamicPayment ? ProfileSplitTender.selected(nativeTenders, details,
            changeMode: change > Decimal.zero && !nativeTenders.containsKey(changeMode) ? changeMode : null) : null;
          final mixedAccounts = mixed && !dynamicPayment ? MixedCashTender.accounts(details) : null;
          final cross = selectedModes != null && ProfileSplitTender.usesClearing(nativeTenders, selectedModes, currency, changeMode, change);
          if (mixed && !dynamicPayment && mixedAccounts == null) throw const FormatException('Mixed cash configuration unavailable.');
          final payload = <String, dynamic>{
            ...basePayload,
            'expected_total': total.toString(),
            'expected_currency': currency,
            'expected_rate': rate.toString(),
            if (mixed && !dynamicPayment) 'expected_accounts': jsonEncode(mixedAccounts),
            if (dynamicPayment) 'expected_modes': jsonEncode(selectedModes),
            if (dynamicPayment && cross) 'expected_clearing': details[nativeTenders.keys.first]['profile_clearing'],
            if (dynamicPayment) 'change_mode': tender['change_mode'],
            if (dynamicPayment) 'manual_confirmed': tender['manual_confirmed'],
            'tenders': jsonEncode(tender['tenders']),
            'change_currency': tender['change_currency'],
            'change_amount': tender['change_amount'],
            'remark': tender['remark'],
          };
          _pendingCartId = requestId;
          final receipt = await _paymentService.submit(payload);
          confirmed = true;
          await _finishPayment(receipt, clearCart: true, payload: payload);
          return;
        } catch (error) {
          debugPrint('POS complete payment: $error');
          if (!mounted) return;
          if (confirmed) {
            _showSearchError('Invoice submitted. Use F10 to reprint.');
            return;
          }
          await _refreshPendingPayment();
          if (!mounted) return;
          if (_hasPendingPayment) {
            Map<String, dynamic>? pending;
            try {
              pending = await _paymentService.pending();
            } catch (_) {
              // Storage cannot be verified. Do not allow a new payment.
            }
            if (!mounted) return;
            if (pending != null) {
              await _resolvePending(pending);
            } else {
              await showPaymentNotice(context, notice: PaymentNotice.pending,
                message: 'Payment status unavailable. Check ERPNext.');
            }
            return;
          }
          final retry = await showPaymentNotice(context, notice: PaymentNotice.failed,
            message: LivePaymentService.describe(error), action: 'Retry');
          if (!retry || !mounted) return;
          // Start with a fresh server quote and explicit tender confirmation.
          // A pending or unverifiable submission never reaches this branch.
        }
      }
    } finally {
      if (mounted) {
        await _refreshPendingPayment();
        if (mounted) {
          setState(() => _busy = false);
          _restoreScanFocus();
        }
      }
    }
  }

  Future<void> _closeShift() async {
    if (_busy || _offlineSyncing || widget.setup.openingEntry == null || _paymentLocked()) return;
    await _refreshOfflineQueue();
    if (!mounted || _busy || _offlineSyncing) return;
    if (_connectionStatus != 'Online' || !_offlineQueueReady || _offlineRows.isNotEmpty || _offlineSaveUncertain) {
      _showSearchError('Reconnect and sync all offline sales before closing the shift.');
      return;
    }
    if (_cart.isNotEmpty) {
      _showSearchError('Hold or complete the unsaved cart before closing the shift.');
      return;
    }
    setState(() => _busy = true);
    try {
      final closed = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => ShiftDialog(session: widget.session, setup: widget.setup, opening: false),
      );
      if (mounted && closed == true) {
        if (_closeRequired && widget.onRequiredShiftClosed != null) {
          await widget.onRequiredShiftClosed!();
        } else {
          Navigator.of(context).pop(true);
        }
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (!_closeRequired) _restoreScanFocus();
      }
    }
  }

  Future<void> _exit() async {
    if (_busy || _offlineSyncing || _paymentLocked()) return;
    await _refreshOfflineQueue();
    if (!mounted || _busy || _offlineSyncing) return;
    if (!_offlineQueueReady || _offlineRows.isNotEmpty || _offlineSaveUncertain) {
      _showSearchError('Sync all offline sales before signing out.');
      return;
    }
    if (_cart.isNotEmpty) {
      final discard = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Discard cart?'),
          content: const Text('This cart has not been saved or posted to ERPNext.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Discard')),
          ],
        ),
      );
      if (discard != true) return;
    }
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _editQuantity() async {
    final index = _selected;
    if (_busy || index < 0 || index >= _cart.length) return;
    final value = await numberDialog(context, 'Quantity', _cart[index].qty.toString());
    if (mounted && value != null && index < _cart.length) {
      _quantity(index, value);
    }
    _restoreScanFocus();
  }

  Widget _cell(Widget child, int flex, {Alignment align = Alignment.centerLeft}) =>
      Expanded(flex: flex, child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Align(alignment: align, child: child),
      ));

  Widget _heading(String label, int flex, {Alignment align = Alignment.centerLeft}) =>
      _cell(Text(label, textAlign: align == Alignment.centerRight ? TextAlign.right : align == Alignment.center ? TextAlign.center : TextAlign.left, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)), flex, align: align);

  // Promotion lines are display-only. Never add them to _cart, since the
  // ERPNext preview and payment endpoints regenerate them from paid quantities.
  Map<(String, String), Decimal> get _visibleFreeQuantities {
    if (_cart.isEmpty || _previewLoading) return {};
    if (_serverOffline) {
      final rows = _offlineQuote?.snapshot['items'];
      if (rows is! List) return {};
      try {
        return verifiedPreviewPricing(jsonDecode(_offlineItems) as List, rows).freeQuantities;
      } on FormatException {
        return {};
      }
    }
    if (_connectionStatus != 'Online' || _preview == null) return {};
    return _onlineFreeQuantities;
  }

  Widget _freeCartRow(LiveItem item, Decimal qty) => Container(
    color: const Color(0xffecfdf5),
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Row(children: [
      _cell(const Icon(Icons.card_giftcard, size: 16, color: green), 4),
      _cell(Column(mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('${item.name} · FOC', style: const TextStyle(color: green, fontWeight: FontWeight.w600)),
          Text('${item.code} · Free item ($_primaryCurrency)',
            style: const TextStyle(color: muted, fontSize: 11)),
        ]), 30),
      _cell(Text(item.uom), 10),
      _cell(Text(qty.toString(), style: const TextStyle(color: green, fontWeight: FontWeight.bold)), 20,
        align: Alignment.center),
      _cell(Text(_money(Decimal.zero, _primaryCurrency), style: const TextStyle(color: green)), 15,
        align: Alignment.centerRight),
      _cell(Text(_money(Decimal.zero, _primaryCurrency), style: const TextStyle(color: green, fontWeight: FontWeight.bold)), 16,
        align: Alignment.centerRight),
      _cell(const SizedBox.shrink(), 5),
    ]),
  );

  Widget _cartTable() {
    final freeQuantities = _visibleFreeQuantities;
    final freeTotal = freeQuantities.values.fold<Decimal>(Decimal.zero, (sum, qty) => sum + qty);
    final start = _page * _pageSize;
    final visible = _cart.skip(start).take(_pageSize).toList();
    return Panel(child: Column(children: [
      Container(color: blueTint, height: 45, child: Row(children: [
        _heading('#', 4),
        _heading('ITEM DESCRIPTION', 30),
        _heading('UOM', 10),
        _heading('QTY', 20, align: Alignment.center),
        _heading('PRICE\n$_primaryCurrency${_secondaryCurrency == null ? "" : " / $_secondaryCurrency"}', 15, align: Alignment.centerRight),
        _heading('AMOUNT\n$_primaryCurrency${_secondaryCurrency == null ? "" : " / $_secondaryCurrency"}', 16, align: Alignment.centerRight),
        _heading('', 5),
      ])),
      Expanded(child: visible.isEmpty
        ? const Center(child: Text('Scan an item to begin a new sale.', style: TextStyle(color: muted)))
        : ListView.builder(itemCount: visible.length, itemBuilder: (context, index) {
            final row = visible[index];
            final i = start + index;
            final freeQty = freeQuantities[(row.item.code, row.item.uom)];
            return Column(children: [
              InkWell(
                onTap: _busy ? null : () => setState(() => _selected = i),
                child: Container(
                  color: _selected == i ? blueSelected
                      : index.isOdd ? const Color(0xfff7f8f9) : Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Row(children: [
                    _cell(Text('${i + 1}'), 4),
                    _cell(Column(mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(row.item.name),
                        Text(row.item.code, style: const TextStyle(color: muted, fontSize: 11)),
                      ]), 30),
                    _cell(Text(row.item.uom), 10),
                    _cell(FittedBox(fit: BoxFit.scaleDown, child: Row(mainAxisSize: MainAxisSize.min, children: [
                      IconButton(onPressed: _busy ? null : () => _quantity(i, row.qty - 1), icon: const Icon(Icons.remove, size: 18)),
                      Text('${row.qty}', style: const TextStyle(fontWeight: FontWeight.bold)),
                      IconButton(onPressed: _busy ? null : () => _quantity(i, row.qty + 1), icon: const Icon(Icons.add, size: 18)),
                    ])), 20, align: Alignment.center),
                    _cell(_dualAmount(null, listed: _linePrices(row.item, 1)), 15, align: Alignment.centerRight),
                    _cell(_dualAmount(null, bold: true, listed: _linePrices(row.item, row.qty)), 16, align: Alignment.centerRight),
                    _cell(FittedBox(child: IconButton(onPressed: _busy ? null : () => _quantity(i, 0), icon: const Icon(Icons.close, color: red))), 5),
                  ]),
                ),
              ),
              if (freeQty != null && freeQty > Decimal.zero)
                _freeCartRow(row.item, freeQty),
            ]);
          })),
      const Divider(height: 1),
      Padding(padding: const EdgeInsets.symmetric(horizontal: 10), child: Row(children: [
        Text('Total Lines: ${_cart.length}'),
        const SizedBox(width: 12),
        Text(freeTotal > Decimal.zero
            ? 'Paid Qty: $_qty + $freeTotal FOC'
            : 'Total Qty: $_qty'),
        const Spacer(),
        const Text('10 / page', style: TextStyle(color: muted, fontSize: 12)),
        IconButton(onPressed: _busy || _page == 0 ? null : () => setState(() => _page--), icon: const Icon(Icons.chevron_left)),
        Text('${_page + 1} / $_pages'),
        IconButton(onPressed: _busy || _page + 1 >= _pages ? null : () => setState(() => _page++), icon: const Icon(Icons.chevron_right)),
      ])),
    ]));
  }

  Widget _summaryStatus(String message, {bool error = false}) => SizedBox(
    height: 18,
    child: Tooltip(
      message: message,
      child: Text(message, maxLines: 1, overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.right,
        style: TextStyle(color: error ? red : muted, fontSize: 11)),
    ),
  );

  Widget _summary() => Panel(
    child: LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxHeight < 430;
        final inset = compact ? 10.0 : 20.0;
        return Padding(
          padding: EdgeInsets.all(inset),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: LayoutBuilder(
                  builder: (context, area) => FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.topCenter,
                    child: SizedBox(
                      width: area.maxWidth,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(color: blue, borderRadius: BorderRadius.circular(6)),
                            child: Row(children: [
                            const Expanded(child: Text('PAYMENT SUMMARY', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white))),
                            IconButton(
                              tooltip: 'Refresh totals and exchange rate',
                              onPressed: _busy || _previewLoading || _exchangeLoading ? null : _refreshTotals,
                              icon: const Icon(Icons.refresh, color: Colors.white),
                              constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                              padding: const EdgeInsets.all(6),
                            ),
                          ])),
                          const SizedBox(height: 6),
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: Row(children: [
                              const Text('Subtotal', style: TextStyle(color: muted)),
                              const SizedBox(width: 8),
                              Expanded(child: Align(alignment: Alignment.centerRight, child: _dualAmount(null, bold: true, listed: _summaryPrices(_subtotalFor)))),
                            ]),
                          ),
                          for (final entry in [('Discount', false), ('Additional Tax', true)])
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: Row(children: [
                                Text(entry.$1, style: const TextStyle(color: muted)),
                                const SizedBox(width: 8),
                                Expanded(child: Align(alignment: Alignment.centerRight,
                                  child: _dualAmount(null, bold: true, listed: _summaryPrices((currency) => _adjustmentFor(currency, tax: entry.$2))))),
                              ]),
                            ),
                          const Divider(height: 16),
                          Text('ESTIMATED TOTAL · $_primaryCurrency',
                            maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: muted)),
                          Align(alignment: Alignment.centerRight, child: _dualAmount(null, large: true, listed: _summaryPrices(_totalFor))),
                          // Reserve status space even when requests finish, so
                          // the outer FittedBox never rescales the summary.
                          _summaryStatus(
                            _previewError ?? _comparisonError ??
                                (_previewLoading || _comparisonLoading
                                    ? 'Updating totals…' : ''),
                            error: _previewError != null,
                          ),
                          _summaryStatus(
                            _exchangeError ?? (_exchange == null ? '' :
                                '1 USD = ${_money(_exchange!.usdToKhr, "KHR")}'),
                            error: _exchangeError != null,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 6),
              SizedBox(
                height: compact ? 44 : 60,
                child: FilledButton(onPressed: _canPay ? _openPayment : null,
                  child: FittedBox(fit: BoxFit.scaleDown, child: Text(_serverOffline ? 'OFFLINE CASH (F8)' : 'PAYMENT (F8)', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)))),
              ),
              const SizedBox(height: 6),
              Row(children: [
                Expanded(child: OutlinedButton(onPressed: _canHold ? _holdSale : null, child: const FittedBox(fit: BoxFit.scaleDown, child: Text('Hold')))),
                const SizedBox(width: 8),
                Expanded(child: OutlinedButton(onPressed: _canRecall ? _recallSale : null, child: FittedBox(fit: BoxFit.scaleDown, child: Text('Recall (${_held.length})')))),
              ]),
            ],
          ),
        );
      },
    ),
  );

  Widget _requiredClosePage() {
    final setup = widget.setup;
    final ready = !_busy && !_offlineSyncing && !_paymentChecking && !_hasPendingPayment &&
        !_offlineSaveUncertain && _offlineQueueReady && _offlineRows.isEmpty &&
        _connectionStatus == 'Online';
    return PopScope(
      canPop: ready,
      child: Scaffold(
        appBar: AppBar(title: const Text('BCN POS'), automaticallyImplyLeading: false,
          backgroundColor: blue, foregroundColor: Colors.white,
          actions: [TextButton(onPressed: _busy ? null : _exit,
            child: const Text('Sign Out', style: TextStyle(color: Colors.white)))]),
        body: Center(child: SingleChildScrollView(padding: const EdgeInsets.all(24),
          child: SizedBox(width: 460, child: Card(child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              const Icon(Icons.warning_amber_rounded, size: 48, color: Colors.orange),
              const SizedBox(height: 12),
              const Text('Close Shift Required', textAlign: TextAlign.center,
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              Text(setup.shiftCloseReason!, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              Text('POS Profile: ${setup.profile}'),
              Text('Opening Entry: ${setup.openingEntry}'),
              if (setup.openingDate != null) Text('Opening Date: ${setup.openingDate}'),
              _connectionIndicator(),
              if (_paymentChecking || !_offlineQueueReady)
                const Text('Checking saved payments and offline sales…'),
              if (_hasPendingPayment)
                OutlinedButton(onPressed: _canPay ? _openPayment : null, child: const Text('Resolve Pending Payment')),
              if (_offlineRows.isNotEmpty)
                OutlinedButton(onPressed: _busy || _offlineSyncing ? null : _showOfflineSales,
                  child: Text('Offline Sales (${_offlineRows.length}) — Sync First')),
              if (!_offlineQueueReady && !_busy)
                TextButton(onPressed: _refreshOfflineQueue, child: const Text('Refresh Offline Sales')),
              const SizedBox(height: 12),
              FilledButton.icon(onPressed: ready ? _closeShift : null,
                icon: const Icon(Icons.lock_outline), label: const Text('Close Shift')),
            ]),
          ))),
        )),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_closeRequired) return _requiredClosePage();
    final setup = widget.setup;
    final actions = <(String, VoidCallback?)>[
      ('F2 Search', _busy ? null : _search),
      ('F3 Qty', _busy || _selected < 0 ? null : _editQuantity),
      ('F4 Hold', _canHold ? _holdSale : null), ('F5 Recall', _canRecall ? _recallSale : null), ('F6 Customer', _busy ? null : _chooseCustomer),
      ('F7 Discount', null), ('F9 History', _busy ? null : _showOfflineReceiptHistory), ('F10 Reprint', _busy || _lastReceipt == null ? null : _reprintLast),
    ];
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.f2): () { if (!_busy || _searching) _search(); },
        const SingleActivator(LogicalKeyboardKey.f3): _editQuantity,
        const SingleActivator(LogicalKeyboardKey.f4): _holdSale,
        const SingleActivator(LogicalKeyboardKey.f5): _recallSale,
        const SingleActivator(LogicalKeyboardKey.f6): _chooseCustomer,
        const SingleActivator(LogicalKeyboardKey.f8): _openPayment,
        const SingleActivator(LogicalKeyboardKey.f9): _showOfflineReceiptHistory,
        const SingleActivator(LogicalKeyboardKey.f10): _reprintLast,
      },
      child: Focus(
        child: Scaffold(body: Column(children: [
          PosHeader(customer: _customer, onCustomer: _busy ? null : _chooseCustomer, branch: setup.profile,
            operatorLabel: '● Shift Open', username: widget.session.fullName,
             priceListLabel: '${setup.priceLists[_primaryCurrency] ?? setup.priceList} · $_primaryCurrency',
            showCloseShift: true, showExit: true,
            showPrinterSettings: true,
            onPrinterSettings: _busy ? null : () async {
              await showPrinterSettings(context);
              if (mounted) _restoreScanFocus();
            },
            onExit: _busy ? null : _exit, exitLabel: 'Sign Out',
            onCloseShift: _busy ? null : _closeShift),
          Expanded(child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
            child: Column(children: [
              Row(children: [
                Expanded(flex: 7, child: SearchBarBox(controller: _query, focus: _focus,
                  hint: 'Scan Barcode / Item Code / Name', icon: Icons.qr_code_scanner, barcode: true,
                  button: 'Search', onSearch: (!_busy || _searching) ? _search : null, primary: true)),
                const SizedBox(width: 15),
                Expanded(flex: 3, child: SearchBarBox(controller: _customerQuery,
                  hint: 'Customer QR / Phone / Code', icon: Icons.person_search,
                  button: 'Find (F6)', onSearch: _busy ? null : _chooseCustomer)),
              ]),
              Row(children: [
                if (_syncing) const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 6),
                Expanded(child: Text(_serverOffline
                    ? (_catalog.local.ready ? 'Offline · Local catalog ready' : 'Offline · Local catalog unavailable or expired')
                    : _syncLabel, style: const TextStyle(color: muted, fontSize: 12))),
                _connectionIndicator(),
                if (_offlineQuote != null && !_serverOffline) const Text('Offline quote ready', style: TextStyle(color: green, fontSize: 12)),
                TextButton.icon(onPressed: _busy ? null : _showOfflineData,
                  icon: Icon(_offlinePrices.book(_customer.code, _primaryCurrency) != null
                    ? Icons.check_circle_outline : Icons.storage,
                    size: 16, color: _offlinePrices.book(_customer.code, _primaryCurrency) != null ? green : muted),
                  label: Text(_pricingSyncing
                    ? 'Offline data · ${_pricingProgress[_pricingActive]?.percentageLabel ?? 'Syncing'}'
                    : 'Offline Data')),
                TextButton(onPressed: _busy || _offlineSyncing ? null : _showOfflineSales,
                  child: Text(_offlineSyncing ? 'Syncing sales…' : !_offlineQueueReady ? 'Sales storage unavailable' : 'Offline Sales (${_offlineRows.length})')),
                TextButton(onPressed: _customerSyncing || _serverOffline ? null : () => _syncCustomers(force: true),
                  child: Text(_customerSyncing ? 'Syncing customers…' : _customerService.cacheReady ? 'Customers ready' : 'Sync customers')),
                TextButton(onPressed: _syncing || _serverOffline ? null : () => _syncCatalog(force: true), child: const Text('Sync items')),
              ]),
              const SizedBox(height: 10),
              Expanded(child: LayoutBuilder(
                builder: (context, area) {
                  final dropdownWidth = ((area.maxWidth - 15) * 0.7)
                      .clamp(0.0, area.maxWidth).toDouble();
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        Expanded(flex: 7, child: _cartTable()),
                        const SizedBox(width: 15),
                        Expanded(flex: 3, child: _summary()),
                      ]),
                      // Float over the cart only. Suggestions never consume
                      // layout height or resize the cart/payment panels.
                      Positioned(
                        top: 0,
                        left: 0,
                        width: dropdownWidth,
                        child: ValueListenableBuilder<List<LiveItem>>(
                          valueListenable: _suggestions,
                          builder: (context, suggestions, _) {
                            final dropdownHeight = (suggestions.length * 60.0)
                                .clamp(0.0, area.maxHeight < 300 ? area.maxHeight : 300.0).toDouble();
                            if (_busy || suggestions.isEmpty || dropdownHeight <= 0 || dropdownWidth <= 0) {
                              return const SizedBox.shrink();
                            }
                            return SizedBox(
                          height: dropdownHeight,
                          child: Material(
                            color: Colors.white,
                            elevation: 8,
                            clipBehavior: Clip.antiAlias,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                              side: const BorderSide(color: line),
                            ),
                            child: ListView.separated(
                              padding: EdgeInsets.zero,
                              itemCount: suggestions.length,
                              separatorBuilder: (_, _) => const Divider(height: 1),
                              itemBuilder: (context, index) {
                                final item = suggestions[index];
                                return SizedBox(
                                  height: 59,
                                  child: ListTile(
                                    dense: true,
                                    title: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                                    subtitle: Text(item.code, maxLines: 1, overflow: TextOverflow.ellipsis),
                                    trailing: Column(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      crossAxisAlignment: CrossAxisAlignment.end,
                                      children: [
                                        Text(_money(item.rate, item.currency)),
                                        if (_listedOtherPrice(item) case final String price)
                                          Text(price, style: const TextStyle(fontSize: 12)),
                                      ],
                                    ),
                                    onTap: _busy || !_canAdd(item) ? null : () {
                                      _query.clear();
                                      _addItem(item);
                                      _restoreScanFocus();
                                    },
                                  ),
                                );
                              },
                            ),
                          ),
                            );
                          },
                        ),
                      ),

                    ],
                  );
                },
              )),
              const SizedBox(height: 8),
              Row(children: [
                for (final action in actions)
                  Expanded(child: Padding(padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: OutlinedButton(onPressed: action.$2, child: Text(action.$1, textAlign: TextAlign.center)))),
              ]),
            ]),
          )),
        ])),
      ),
    );
  }
}

class _MissingPriceDialog extends StatelessWidget {
  const _MissingPriceDialog({required this.item, required this.priceList});
  final LiveItem item;
  final String priceList;

  @override
  Widget build(BuildContext context) => Dialog(
    backgroundColor: Colors.white,
    insetPadding: const EdgeInsets.all(16),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    child: SizedBox(width: 320, child: SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.error_outline, size: 42, color: red),
        const SizedBox(height: 6),
        const Text('Price Not Found', style: TextStyle(color: red, fontSize: 18, fontWeight: FontWeight.bold)),
        const SizedBox(height: 8),
        Text(item.name, textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.w600)),
        Text(item.code, style: const TextStyle(color: muted, fontSize: 12)),
        Text(priceList, textAlign: TextAlign.center, style: const TextStyle(color: muted, fontSize: 12)),
        const SizedBox(height: 12),
        SizedBox(width: double.infinity, child: FilledButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context),
          style: FilledButton.styleFrom(backgroundColor: green, foregroundColor: Colors.white),
          child: const Text('Close'))),
      ]),
    )),
  );
}

class _ItemResults extends StatefulWidget {
  const _ItemResults({required this.catalog, required this.term,
    required this.initial, required this.canAdd, this.exchange});
  final LiveCatalog catalog;
  final String term;
  final List<LiveItem> initial;
  final bool Function(LiveItem) canAdd;
  final LiveExchange? exchange;

  @override
  State<_ItemResults> createState() => _ItemResultsState();
}

class _ItemResultsState extends State<_ItemResults> {
  late List<LiveItem> _rows = widget.initial;
  late final _search = TextEditingController(text: widget.term);
  final _searchFocus = FocusNode();
  final _listFocus = FocusNode();
  final _scroll = ScrollController();
  late String _term = widget.term;
  int _offset = 0;
  int _selected = -1;
  bool _busy = false;
  String? _error;
  static const _rowHeight = 74.0;

  @override
  void initState() {
    super.initState();
    _selected = _rows.indexWhere(widget.canAdd);
  }

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    _listFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _page(int offset, {String? term}) async {
    if (_busy) return;
    final query = term ?? _term;
    setState(() { _busy = true; _error = null; });
    try {
      final rows = await widget.catalog.search(query, offset: offset);
      if (!mounted) return;
      setState(() {
        _rows = rows;
        _offset = offset;
        _term = query;
        _selected = rows.indexWhere(widget.canAdd);
      });
      if (_scroll.hasClients) _scroll.jumpTo(0);
    } catch (error) {
      if (mounted) setState(() => _error = LiveCatalog.describe(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _submitSearch() => _page(0, term: _search.text.trim());

  void _addSelected() {
    if (_busy || _selected < 0 || _selected >= _rows.length ||
        !widget.canAdd(_rows[_selected])) {
      return;
    }
    Navigator.pop(context, _rows[_selected]);
  }

  void _move(int delta) {
    if (_busy || _rows.isEmpty) return;
    var next = _selected < 0 ? (delta > 0 ? 0 : _rows.length - 1) : _selected + delta;
    while (next >= 0 && next < _rows.length && !widget.canAdd(_rows[next])) {
      next += delta;
    }
    if (next < 0 || next >= _rows.length) return;
    setState(() => _selected = next);
    _listFocus.requestFocus();
    if (_scroll.hasClients) {
      final top = next * _rowHeight;
      final bottom = top + _rowHeight;
      final position = _scroll.position;
      if (top < position.pixels || bottom > position.pixels + position.viewportDimension) {
        final target = top < position.pixels ? top : bottom - position.viewportDimension;
        _scroll.jumpTo(target.clamp(0.0, position.maxScrollExtent).toDouble());
      }
    }
  }

  String? _otherPrice(LiveItem item) {
    return _listedOtherPrice(item);
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowDown): () => _move(1),
        const SingleActivator(LogicalKeyboardKey.arrowUp): () => _move(-1),
        const SingleActivator(LogicalKeyboardKey.escape): () { if (!_busy) Navigator.pop(context); },
      },
      child: Dialog(
        clipBehavior: Clip.antiAlias,
        insetPadding: const EdgeInsets.all(24),
        child: SizedBox(
          width: (size.width - 48).clamp(280.0, 940.0).toDouble(),
          height: (size.height - 48).clamp(300.0, 600.0).toDouble(),
          child: Column(children: [
            Container(
              color: blue,
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
              child: Row(children: [
                const PremiumBarcodeIcon(size: 32),
                const SizedBox(width: 12),
                const Expanded(child: Text('Select Item', style: TextStyle(
                  color: Colors.white, fontSize: 20, fontWeight: FontWeight.bold))),
                IconButton(onPressed: _busy ? null : () => Navigator.pop(context),
                  icon: const Icon(Icons.close, color: Colors.white)),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Row(children: [
                Expanded(child: TextField(
                  controller: _search, focusNode: _searchFocus,
                  enabled: !_busy,
                  onSubmitted: (_) => _submitSearch(),
                  decoration: InputDecoration(
                    hintText: 'Barcode / Item Code / Name',
                    prefixIcon: const Padding(padding: EdgeInsets.all(8), child: PremiumBarcodeIcon(size: 28)),
                    suffixIcon: IconButton(onPressed: _busy ? null : () {
                      _search.clear();
                      _searchFocus.requestFocus();
                    }, icon: const Icon(Icons.clear)),
                  ),
                )),
                const SizedBox(width: 10),
                FilledButton.icon(onPressed: _busy ? null : _submitSearch,
                  icon: const Icon(Icons.search), label: const Text('Search')),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Row(children: [
                Expanded(child: Text(_rows.isEmpty ? 'No items on this page' :
                  'Items ${_offset + 1}–${_offset + _rows.length}', style: const TextStyle(color: muted))),
                if (_busy) const Text('Searching…', style: TextStyle(color: muted)),
                Flexible(child: Text('${widget.catalog.setup.priceList} · ${widget.catalog.setup.currency}',
                  textAlign: TextAlign.right, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: muted, fontSize: 12))),
              ]),
            ),
            if (_error != null) Padding(padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(_error!, style: const TextStyle(color: red))),
            Container(
              color: blueTint,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: const Row(children: [
                Expanded(flex: 5, child: Text('ITEM DESCRIPTION', style: TextStyle(fontWeight: FontWeight.bold))),
                Expanded(flex: 2, child: Text('UOM', style: TextStyle(fontWeight: FontWeight.bold))),
                Expanded(flex: 2, child: Text('PRICE', textAlign: TextAlign.right, style: TextStyle(fontWeight: FontWeight.bold))),
                SizedBox(width: 36),
              ]),
            ),
            Expanded(child: Focus(
              focusNode: _listFocus,
              autofocus: true,
              onKeyEvent: (_, event) {
                if (event is KeyDownEvent && (event.logicalKey == LogicalKeyboardKey.enter ||
                    event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
                  _addSelected();
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: _rows.isEmpty ? const Center(child: Text('No items found')) :
                ListView.builder(controller: _scroll, itemExtent: _rowHeight,
                  itemCount: _rows.length, itemBuilder: (context, i) {
                    final item = _rows[i];
                    final enabled = widget.canAdd(item) && !_busy;
                    final selected = _selected == i;
                    final secondary = _otherPrice(item);
                    return Material(
                      color: selected ? blueSelected : Colors.white,
                      child: InkWell(
                        onTap: enabled ? () {
                          setState(() => _selected = i);
                          _listFocus.requestFocus();
                        } : !_busy && item.rate == null ? () => showDialog<void>(
                          context: context, builder: (_) => _MissingPriceDialog(
                            item: item, priceList: widget.catalog.setup.priceList)) : null,
                        onDoubleTap: enabled ? () {
                          Navigator.pop(context, item);
                        } : null,
                        child: Container(
                          decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: line))),
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                          child: Row(children: [
                            Expanded(flex: 5, child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontWeight: FontWeight.w600, color: enabled ? Colors.black87 : muted)),
                                Text(item.code, maxLines: 1, overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 12, color: muted)),
                                Text(!widget.canAdd(item) ? 'Missing or incompatible price' :
                                  (item.barcode.isEmpty ? 'Stock: ${item.stock ?? "Unknown"}' : item.barcode),
                                  maxLines: 1, overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 11, color: muted)),
                              ],
                            )),
                            Expanded(flex: 2, child: Text(item.uom, overflow: TextOverflow.ellipsis)),
                            Expanded(flex: 2, child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(_money(item.rate, item.currency), maxLines: 1, overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(color: green, fontWeight: FontWeight.bold)),
                                if (secondary != null) Text(secondary, maxLines: 1, overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(color: muted, fontSize: 12)),
                              ],
                            )),
                            SizedBox(width: 36, child: Icon(selected ? Icons.check_circle : Icons.radio_button_unchecked,
                              color: selected ? blue : muted, size: 20)),
                          ]),
                        ),
                      ),
                    );
                  }),
            )),
            const Divider(height: 1),
            Padding(padding: const EdgeInsets.all(12), child: Row(children: [
              IconButton(tooltip: 'Previous', onPressed: _busy || _offset == 0 ? null :
                () => _page(_offset - LiveCatalog.pageSize), icon: const Icon(Icons.chevron_left)),
              Text('Page ${_offset ~/ LiveCatalog.pageSize + 1}'),
              IconButton(tooltip: 'Next', onPressed: _busy || _rows.length < LiveCatalog.pageSize ? null :
                () => _page(_offset + LiveCatalog.pageSize), icon: const Icon(Icons.chevron_right)),
              const Expanded(child: Text('↑ ↓ Select · Enter Add', textAlign: TextAlign.center,
                style: TextStyle(color: muted, fontSize: 12))),
              TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('Cancel')),
              const SizedBox(width: 8),
              FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: green),
                onPressed: _busy || _selected < 0 || _selected >= _rows.length ||
                  !widget.canAdd(_rows[_selected]) ? null : _addSelected,
                icon: const Icon(Icons.add_shopping_cart), label: const Text('Add Item')),
            ])),
          ]),
        ),
      ),
    );
  }
}

String _symbol(String currency) => switch (currency) {
  'USD' => r'$',
  'KHR' => '៛',
  'MMK' => 'K',
  'THB' => '฿',
  'EUR' => '€',
  'GBP' => '£',
  _ => currency,
};

String? _listedOtherPrice(LiveItem item) {
  if (!LiveExchange.supports(item.currency)) return null;
  final other = item.currency == 'USD' ? 'KHR' : 'USD';
  final rate = item.priceFor(other);
  return rate == null ? null : _money(rate, other);
}

String _money(Object? value, String currency) {
  if (value == null) return '—';
  final amount = num.tryParse(value.toString());
  if (amount == null || !amount.isFinite) return '—';
  return NumberFormat.currency(
    locale: 'en_US',
    name: currency,
    symbol: _symbol(currency),
    decimalDigits: currency == 'KHR' ? 0 : null,
  ).format(amount);
}
