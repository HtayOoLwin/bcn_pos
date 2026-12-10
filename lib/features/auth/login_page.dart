import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../../core/server_config.dart';
import '../../core/theme.dart';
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

  Future<void> _submit() async {
    if (_busy || !(_form.currentState?.validate() ?? false)) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    AuthSession? session;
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
      var result = await PosBootstrap.load(activeSession);
      if (!mounted) return;
      if (result.setup == null) {
        final selected = await showDialog<String>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _ProfileDialog(options: result.options),
        );
        if (!mounted || selected == null) return;
        result = await PosBootstrap.load(activeSession, profileName: selected);
        if (!mounted) return;
      }
      final setup = result.setup;
      if (setup == null) {
        throw const FormatException('POS Profile selection was not completed.');
      }
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => PosWorkspace(session: activeSession, setup: setup),
        ),
      );
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = error.message.toString());
    } catch (_) {
      if (mounted) setState(() => _error = 'Sign in failed.');
    } finally {
      await session?.logout();
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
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
                  child: Form(
                    key: _form,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (!wide)
                          const Icon(Icons.point_of_sale, color: red, size: 48),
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
                          activeColor: red,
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
                            style: FilledButton.styleFrom(backgroundColor: red),
                            onPressed: _busy ? null : _submit,
                            child: _busy
                              ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2))
                              : const Text('Sign In  →'),
                          ),
                        ),
                        SizedBox(height: gap),
                        const Divider(height: 1),
                        const SizedBox(height: 8),
                        const Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                          Icon(Icons.verified_user_outlined, color: green, size: 18),
                          SizedBox(width: 8),
                          Text('Secure ERPNext Login', style: TextStyle(color: muted)),
                        ]),
                        const SizedBox(height: 6),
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

class _BrandPanel extends StatelessWidget {
  const _BrandPanel();

  @override
  Widget build(BuildContext context) {
    return Container(
      color: red,
      alignment: Alignment.center,
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.point_of_sale, size: 112, color: Colors.white),
            const SizedBox(height: 24),
            const Text('BCN POS', style: TextStyle(color: Colors.white, fontSize: 38, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text('Smart Retail Solution', style: TextStyle(color: Colors.white, fontSize: 20)),
            const SizedBox(height: 8),
            const Text('Fast. Reliable. Connected.', style: TextStyle(color: Colors.white70)),
            const SizedBox(height: 24),
            const Divider(color: Colors.white38),
            for (final feature in ['Fast Barcode Scanning', 'Offline Ready Architecture', 'ERPNext Integration', 'Multi-Currency Support'])
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  const Icon(Icons.check_circle_outline, color: Colors.white, size: 18),
                  const SizedBox(width: 10),
                  Text(feature, style: const TextStyle(color: Colors.white)),
                ]),
              ),
          ],
        ),
      ),
    );
  }
}

class _ProfileDialog extends StatefulWidget {
  const _ProfileDialog({required this.options});
  final List<PosProfileOption> options;

  @override
  State<_ProfileDialog> createState() => _ProfileDialogState();
}

class _ProfileDialogState extends State<_ProfileDialog> {
  String? selected;
  late final List<PosProfileOption> _ordered;

  @override
  void initState() {
    super.initState();
    _ordered = [...widget.options]..sort((a, b) {
      if (a.isDefault != b.isDefault) return a.isDefault ? -1 : 1;
      return a.name.compareTo(b.name);
    });
    final defaults = _ordered.where((item) => item.isDefault).toList();
    if (defaults.length == 1) {
      selected = defaults.single.name;
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Select POS Profile'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final item in _ordered)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Material(
                    color: selected == item.name
                        ? const Color(0xfffff3f4)
                        : Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                      side: BorderSide(color: selected == item.name ? red : line),
                    ),
                    child: ListTile(
                      leading: const Icon(Icons.point_of_sale),
                      title: Text(item.name),
                      subtitle: Text(
                        [item.company, item.warehouse, if (item.isDefault) 'Default POS Profile'].join(' · '),
                      ),
                      trailing: Icon(
                        selected == item.name ? Icons.check_circle : Icons.radio_button_unchecked,
                        color: selected == item.name ? red : muted,
                      ),
                      onTap: () => setState(() => selected = item.name),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: red),
          onPressed: selected == null ? null : () => Navigator.of(context).pop(selected),
          child: const Text('Continue'),
        ),
      ],
    );
  }
}
