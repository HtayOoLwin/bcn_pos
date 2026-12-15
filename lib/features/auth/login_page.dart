import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../../core/server_config.dart';
import '../../core/theme.dart';
import '../../core/bcn_logo.dart';
import 'auth_service.dart';
import 'auth_session.dart';
import '../pos/pos_bootstrap.dart';
import '../pos/pos_workspace.dart';

class LoginPage extends StatefulWidget {
  const LoginPage({super.key, required this.onDemo});
  final VoidCallback? onDemo;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final _form = GlobalKey<FormState>();
  final _server = TextEditingController(text: ServerConfig.fixedUrl);
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _storage = const FlutterSecureStorage();
  final _auth = AuthService();
  bool _remember = true, _hidden = true, _busy = false;
  String? _error;
  AuthSession? _selectionSession;
  List<PosProfileOption> _options = [];
  String? _selectedProfile;
  String? _activeProfile, _activeOpeningEntry;

  bool _canSelect(String name) =>
      (_activeProfile == null || _activeProfile == name) &&
      _options.any((item) => item.name == name && !item.occupied);

  @override
  void initState() {
    super.initState();
    _restore();
  }

  Future<void> _restore() async {
    try {
      final server = await _storage.read(key: 'login_server');
      final username = await _storage.read(key: 'login_username');
      if (!mounted || _busy) return;
      if (!ServerConfig.isLocked && _server.text.isEmpty) {
        _server.text = server ?? '';
      }
      if (_username.text.isEmpty) {
        _username.text = username ?? '';
      }
    } catch (_) {
      // Remembered values are optional.
    }
  }

  void _setProfileSelection(AuthSession session, PosBootstrapResult result) {
    final ordered = [...result.options]..sort((a, b) {
      if (a.isDefault != b.isDefault) return a.isDefault ? -1 : 1;
      return a.name.compareTo(b.name);
    });
    final available = ordered.where((item) => !item.occupied &&
        (result.activeProfile == null || item.name == result.activeProfile)).toList();
    final defaults = available.where((item) => item.isDefault).toList();
    setState(() {
      _selectionSession = session;
      _options = ordered;
      _activeProfile = result.activeProfile;
      _activeOpeningEntry = result.activeOpeningEntry;
      _selectedProfile = available.isEmpty ? null :
          (defaults.length == 1 ? defaults.single.name : available.first.name);
    });
  }

  Future<void> _submit() async {
    if (_busy || !(_form.currentState?.validate() ?? false)) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    AuthSession? session;
    var keepSession = false;
    try {
      session = await _auth.signIn(_server.text, _username.text, _password.text);
      if (!mounted) return;
      _password.clear();
      try {
        if (_remember) {
          await _storage.write(key: 'login_server', value: _server.text.trim());
          await _storage.write(key: 'login_username', value: _username.text.trim());
        } else {
          await _storage.delete(key: 'login_server');
          await _storage.delete(key: 'login_username');
        }
      } catch (_) {
        // Storage failure must not invalidate authentication.
      }
      if (!mounted) return;
      final activeSession = session;
      final result = await PosBootstrap.load(activeSession);
      if (!mounted) return;
      final setup = result.setup;
      if (setup == null) {
        _setProfileSelection(activeSession, result);
        keepSession = true;
        return;
      }
      final closed = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => PosWorkspace(session: activeSession, setup: setup),
        ),
      );
      if (closed == true && mounted) {
        final next = await PosBootstrap.load(activeSession);
        if (mounted && next.setup == null) {
          _setProfileSelection(activeSession, next);
          keepSession = true;
        }
      }
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = error.message.toString());
    } catch (_) {
      if (mounted) setState(() => _error = 'Sign in failed.');
    } finally {
      if (!keepSession) await session?.logout();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _continueProfile() async {
    final session = _selectionSession;
    final selected = _selectedProfile;
    if (_busy || session == null || selected == null || !_canSelect(selected)) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    var opened = false;
    try {
      final result = await PosBootstrap.load(session, profileName: selected);
      if (!mounted) return;
      final setup = result.setup;
      if (setup == null) {
        throw const FormatException('POS Profile selection was not completed.');
      }
      opened = true;
      final closed = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (_) => PosWorkspace(session: session, setup: setup),
        ),
      );
      if (closed == true && mounted) {
        final next = await PosBootstrap.load(session);
        if (mounted && next.setup == null) {
          _setProfileSelection(session, next);
          opened = false;
        }
      }
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = error.message.toString());
    } catch (_) {
      if (mounted) setState(() => _error = 'Unable to open POS. Try again or sign in again.');
    } finally {
      if (opened) {
        await session.logout();
      }
      if (mounted) {
        setState(() {
          _busy = false;
          if (opened) {
            _selectionSession = null;
            _options = [];
            _selectedProfile = null;
            _activeProfile = null;
            _activeOpeningEntry = null;
          }
        });
      }
    }
  }

  Future<void> _refreshProfiles() async {
    final session = _selectionSession;
    if (_busy || session == null) return;
    setState(() { _busy = true; _error = null; });
    try {
      final result = await PosBootstrap.load(session);
      if (!mounted) return;
      if (result.setup == null) {
        _setProfileSelection(session, result);
      } else {
        final setup = result.setup!;
        _setProfileSelection(session, PosBootstrapResult(
          options: [PosProfileOption(name: setup.profile, company: setup.company,
            warehouse: setup.warehouse, isDefault: true)],
          activeProfile: setup.openingEntry == null ? null : setup.profile,
          activeOpeningEntry: setup.openingEntry,
        ));
      }
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = error.message.toString());
    } catch (_) {
      if (mounted) setState(() => _error = 'Unable to refresh profile status.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _backToSignIn() async {
    if (_busy) return;
    final session = _selectionSession;
    setState(() {
      _busy = true;
      _error = null;
    });
    await session?.logout();
    if (!mounted) return;
    setState(() {
      _selectionSession = null;
      _options = [];
      _selectedProfile = null;
      _activeProfile = null;
      _activeOpeningEntry = null;
      _busy = false;
    });
  }

  Widget _profilePanel(bool compact) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('Welcome, ${_selectionSession!.fullName}',
        style: TextStyle(fontSize: compact ? 23 : 26, fontWeight: FontWeight.w700)),
      Row(children: [
        const Expanded(child: Text('Select POS Profile', style: TextStyle(color: muted))),
        TextButton.icon(
          onPressed: _busy ? null : _refreshProfiles,
          icon: const Icon(Icons.refresh, size: 17),
          label: const Text('Refresh'),
        ),
      ]),
      const SizedBox(height: 4),
      ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 280),
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final item in _options)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Material(
                  color: _selectedProfile == item.name ? blueSelected
                    : _canSelect(item.name) ? Colors.white : const Color(0xfff8f9fa),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                    side: BorderSide(color: _selectedProfile == item.name ? blue : line),
                  ),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: _busy || !_canSelect(item.name) ? null
                      : () => setState(() => _selectedProfile = item.name),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      child: Row(children: [
                        Icon(_canSelect(item.name) ? Icons.point_of_sale : Icons.lock_outline,
                          color: _canSelect(item.name) ? blue : muted, size: 23),
                        const SizedBox(width: 10),
                        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(item.name, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600,
                            color: _canSelect(item.name) ? null : muted)),
                          Text(item.company, maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: muted, fontSize: 12)),
                          Text(item.warehouse, maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: muted, fontSize: 12)),
                        ])),
                        const SizedBox(width: 8),
                        Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                          if (_canSelect(item.name))
                            Icon(_selectedProfile == item.name ? Icons.check_circle : Icons.radio_button_unchecked,
                              size: 18, color: _selectedProfile == item.name ? blue : muted),
                          Text(item.occupied ? 'Occupied' : item.name == _activeProfile ? 'My Active Shift'
                            : !_canSelect(item.name) ? 'Locked' : item.isDefault ? 'Default' : 'Available',
                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600,
                              color: item.occupied ? Colors.deepOrange : _canSelect(item.name) ? green : muted)),
                        ]),
                      ]),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
      if (_activeProfile != null && (_activeOpeningEntry ?? '').isNotEmpty)
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(color: const Color(0xffedf8f1), borderRadius: BorderRadius.circular(6)),
          child: Row(children: [
            const Icon(Icons.check_circle_outline, color: green, size: 16),
            const SizedBox(width: 6),
            Expanded(child: Text(_activeOpeningEntry!, style: const TextStyle(color: green, fontSize: 12))),
          ]),
        ),
      if (_selectedProfile == null)
        const Padding(padding: EdgeInsets.only(top: 6),
          child: Text('No available POS profile.', style: TextStyle(color: muted))),
      if (_error != null)
        Padding(padding: const EdgeInsets.only(top: 6), child: Text(_error!, style: const TextStyle(color: red))),
      const SizedBox(height: 10),
      SizedBox(height: 40, child: FilledButton(
        style: FilledButton.styleFrom(backgroundColor: blue),
        onPressed: _busy || _selectedProfile == null || !_canSelect(_selectedProfile!) ? null : _continueProfile,
        child: _busy
          ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
          : Text(_selectedProfile == null ? 'Continue' : 'Continue to $_selectedProfile  →'),
      )),
      TextButton(onPressed: _busy ? null : _backToSignIn,
        child: const Text('← Back to Sign In')),
      const Divider(height: 1),
      const SizedBox(height: 6),
      const Text('BCN POS v1.0.0', textAlign: TextAlign.center,
        style: TextStyle(color: muted, fontSize: 12)),
    ],
  );

  @override
  void dispose() {
    final session = _selectionSession;
    if (session != null) unawaited(session.logout());
    _server.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: LayoutBuilder(builder: (context, constraints) {
        final wide = constraints.maxWidth >= 760;
        final compact = constraints.maxHeight < 800;
        final gap = compact ? 12.0 : 20.0;
        return Row(children: [
          if (wide)
            const Expanded(flex: 42, child: _BrandPanel()),
          Expanded(
            flex: 58,
            child: Center(
              child: SingleChildScrollView(
                padding: EdgeInsets.symmetric(horizontal: 32, vertical: compact ? 12 : 24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 430),
                  child: _selectionSession != null ? _profilePanel(compact) : Form(
                    key: _form,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (!wide)
                          const Center(child: _LogoCard(size: 112)),
                        Text('Welcome back', style: TextStyle(fontSize: compact ? 28 : 32, fontWeight: FontWeight.w700)),
                        const SizedBox(height: 8),
                        const Text('Sign in to your POS account.', style: TextStyle(color: muted)),
                        SizedBox(height: gap),
                        const Text('ERPNext Server URL'),
                        const SizedBox(height: 4),
                        TextFormField(
                          controller: _server,
                          readOnly: ServerConfig.isLocked,
                          enabled: !_busy,
                          decoration: InputDecoration(
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                            hintText: 'https://your-site.frappe.cloud',
                            prefixIcon: const Icon(Icons.language),
                            suffixIcon: ServerConfig.isLocked ? const Icon(Icons.lock_outline) : null,
                          ),
                          validator: (value) {
                            try {
                              ServerConfig.parse(value ?? '');
                              return null;
                            } on FormatException catch (error) {
                              return error.message.toString();
                            }
                          },
                        ),
                        const SizedBox(height: 6),
                        Text(ServerConfig.isLocked ? 'Configured for this client.' : 'Enter your ERPNext site address.', style: const TextStyle(color: muted, fontSize: 12)),
                        SizedBox(height: gap),
                        const Text('Email / Username'),
                        const SizedBox(height: 4),
                        TextFormField(
                          controller: _username,
                          enabled: !_busy,
                          decoration: const InputDecoration(isDense: true, contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 10), prefixIcon: Icon(Icons.person_outline), hintText: 'Enter your username'),
                          validator: (value) => (value ?? '').trim().isEmpty ? 'Username is required.' : null,
                          textInputAction: TextInputAction.next,
                        ),
                        SizedBox(height: gap),
                        const Text('Password'),
                        const SizedBox(height: 4),
                        TextFormField(
                          controller: _password,
                          enabled: !_busy,
                          obscureText: _hidden,
                          decoration: InputDecoration(
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                            prefixIcon: const Icon(Icons.lock_outline),
                            hintText: 'Enter your password',
                            suffixIcon: IconButton(
                              tooltip: _hidden ? 'Show password' : 'Hide password',
                              onPressed: () => setState(() => _hidden = !_hidden),
                              icon: Icon(_hidden ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                            ),
                          ),
                          validator: (value) => (value ?? '').isEmpty ? 'Password is required.' : null,
                          onFieldSubmitted: (_) => _submit(),
                        ),
                        CheckboxListTile(
                          value: _remember,
                          onChanged: _busy ? null : (value) => setState(() => _remember = value ?? false),
                          activeColor: blue,
                          dense: true,
                          visualDensity: VisualDensity.compact,
                          contentPadding: EdgeInsets.zero,
                          controlAffinity: ListTileControlAffinity.leading,
                          title: const Text('Remember server & username'),
                        ),
                        if (_error != null)
                          Padding(padding: const EdgeInsets.only(bottom: 6), child: Text(_error!, style: const TextStyle(color: red))),
                        SizedBox(
                          height: 44,
                          child: FilledButton(
                            style: FilledButton.styleFrom(backgroundColor: blue),
                            onPressed: _busy ? null : _submit,
                            child: _busy
                              ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                              : const Text('Sign In  →'),
                          ),
                        ),
                        SizedBox(height: gap),
                        const Divider(height: 1),
                        const SizedBox(height: 8),
                        const Text('BCN POS v1.0.0 · Powered by BCN', textAlign: TextAlign.center, style: TextStyle(color: muted, fontSize: 12)),
                        if (widget.onDemo != null)
                          TextButton(onPressed: _busy ? null : widget.onDemo, child: const Text('Open offline UI demo (sample data)')),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ]);
      }),
    );
  }
}

class _LogoCard extends StatelessWidget {
  const _LogoCard({required this.size});

  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(size * 0.11),
        boxShadow: const [
          BoxShadow(
            color: Color(0x22000000),
            blurRadius: 24,
            offset: Offset(0, 10),
          ),
        ],
      ),
      child: BcnLogo(size: size),
    );
  }
}

class _BrandPanel extends StatelessWidget {
  const _BrandPanel();

  @override
  Widget build(BuildContext context) {
    return Container(
      color: blue,
      alignment: Alignment.center,
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const _LogoCard(size: 256),
            const SizedBox(height: 24),
            const Text('BCN POS', style: TextStyle(color: Colors.white, fontSize: 38, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text('Smart Retail Solution', style: TextStyle(color: Colors.white, fontSize: 20)),
            const SizedBox(height: 8),
            const Text('Fast. Reliable. Connected.', style: TextStyle(color: Colors.white70)),
            const SizedBox(height: 24),
            const Divider(color: Colors.white38),
            Center(
              child: IntrinsicWidth(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final feature in ['Fast Barcode Scanning', 'Offline Ready Architecture', 'ERPNext Integration', 'Multi-Currency Support'])
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          const Icon(Icons.check_circle_outline, color: Colors.white, size: 18),
                          const SizedBox(width: 10),
                          Expanded(child: Text(feature, style: const TextStyle(color: Colors.white))),
                        ]),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
