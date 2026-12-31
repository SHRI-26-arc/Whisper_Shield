
import 'dart:async';

import 'package:flutter/material.dart';

import 'services/trusted_contacts_store.dart';
import 'services/user_name_store.dart';

export 'services/trusted_contacts_store.dart'
    show TrustedContact, normalizePhoneNumber;

class TrustedContactsScreen extends StatefulWidget {
  const TrustedContactsScreen({super.key});

  @override
  State<TrustedContactsScreen> createState() =>
      _TrustedContactsScreenState();
}

class _TrustedContactsScreenState
    extends State<TrustedContactsScreen> {
  static const TrustedContactsStore _store = TrustedContactsStore();
  static const UserNameStore _nameStore = UserNameStore();

  List<TrustedContact> _contacts = [];
  bool _loading = true;

  final TextEditingController _nameController = TextEditingController();
  Timer? _nameDebounce;
  bool _nameSaved = false;

  @override
  void initState() {
    super.initState();
    _loadContacts();
    _loadUserName();
  }

  @override
  void dispose() {
    _nameDebounce?.cancel();
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _loadUserName() async {
    final name = await _nameStore.load();
    if (!mounted) return;
    setState(() => _nameController.text = name);
  }

  /// Auto-saves the name once typing stops, then shows "Save ho gaya / Saved".
  void _onUserNameChanged(String value) {
    _nameDebounce?.cancel();
    if (_nameSaved) setState(() => _nameSaved = false);
    _nameDebounce = Timer(const Duration(milliseconds: 700), () async {
      await _nameStore.save(value);
      if (!mounted) return;
      setState(() => _nameSaved = true);
    });
  }

  Future<void> _loadContacts() async {
    try {
      final contacts = await _store.loadContacts();

      if (!mounted) return;
      setState(() {
        _contacts = contacts;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _loading = false);
      _showMessage('Could not load saved contacts.');
    }
  }

  Future<void> _saveContacts() async {
    await _store.saveContacts(_contacts);
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _editContact({TrustedContact? existing}) async {
    final nameController = TextEditingController(
      text: existing?.name ?? '',
    );
    final phoneController = TextEditingController(
      text: existing?.phone ?? '',
    );
    final formKey = GlobalKey<FormState>();

    final result = await showDialog<TrustedContact>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          existing == null ? 'Add trusted contact' : 'Edit contact',
        ),
        content: Form(
          key: formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                controller: nameController,
                decoration: const InputDecoration(
                  labelText: 'Contact name',
                  prefixIcon: Icon(Icons.person_outline),
                ),
                textCapitalization: TextCapitalization.words,
                validator: (value) =>
                    value == null || value.trim().isEmpty
                        ? 'Enter a name'
                        : null,
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: phoneController,
                decoration: const InputDecoration(
                  labelText: 'Phone number',
                  prefixIcon: Icon(Icons.phone_outlined),
                ),
                keyboardType: TextInputType.phone,
                validator: (value) {
                  final normalized = normalizePhoneNumber(value ?? '');
                  if (normalized.length < 10 || normalized.length > 15) {
                    return 'Enter a valid phone number (e.g. 9876543210)';
                  }
                  return null;
                },
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              if (!formKey.currentState!.validate()) return;

              final normalized = normalizePhoneNumber(phoneController.text);
              Navigator.pop(
                dialogContext,
                TrustedContact(
                  id: existing?.id ??
                      DateTime.now().microsecondsSinceEpoch.toString(),
                  name: nameController.text.trim(),
                  phone: normalized,
                ),
              );
            },
            child: Text(existing == null ? 'Add' : 'Save'),
          ),
        ],
      ),
    );

    nameController.dispose();
    phoneController.dispose();

    if (result == null || !mounted) return;

    setState(() {
      final index = _contacts.indexWhere((c) => c.id == result.id);

      if (index == -1) {
        _contacts.add(result);
      } else {
        _contacts[index] = result;
      }
    });

    try {
      await _saveContacts();
      if (mounted) {
        _showMessage(
          existing == null ? 'Trusted contact added.' : 'Contact updated.',
        );
      }
    } catch (_) {
      _showMessage('Could not save contacts on this device.');
    }
  }

  Future<void> _deleteContact(TrustedContact contact) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete contact?'),
        content: Text('Remove ${contact.name} from trusted contacts?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    final previous = List<TrustedContact>.from(_contacts);

    setState(() {
      _contacts.removeWhere((c) => c.id == contact.id);
    });

    try {
      await _saveContacts();
      if (mounted) _showMessage('Contact deleted.');
    } catch (_) {
      if (!mounted) return;
      setState(() => _contacts = previous);
      _showMessage('Could not delete contact.');
    }
  }

  Widget _nameField() {
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _nameController,
              onChanged: _onUserNameChanged,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(
                labelText: 'Apna naam / Your name',
                hintText: 'Jaise: Shristi',
                prefixIcon: Icon(Icons.badge_outlined),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _nameSaved ? 'Save ho gaya / Saved' : 'Aapke SOS SMS me ye naam use hoga',
              style: TextStyle(
                color: _nameSaved ? Colors.green : Colors.grey,
                fontSize: 12,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Trusted Contacts'),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _editContact(),
        icon: const Icon(Icons.person_add_alt_1),
        label: const Text('Add contact'),
      ),
      body: Column(
        children: [
          _nameField(),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _contacts.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(28),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.contacts_outlined,
                                size: 64,
                                color: Color(0xFF7C4DFF),
                              ),
                              const SizedBox(height: 16),
                              const Text(
                                'No trusted contacts yet',
                                style: TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 8),
                              const Text(
                                'Add people you trust so you can quickly '
                                'share your emergency message and location.',
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 18),
                              FilledButton.icon(
                                onPressed: () => _editContact(),
                                icon: const Icon(Icons.add),
                                label: const Text('Add first contact'),
                              ),
                            ],
                          ),
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.fromLTRB(16, 16, 16, 90),
                        itemCount: _contacts.length,
                        separatorBuilder: (_, __) =>
                            const SizedBox(height: 10),
                        itemBuilder: (context, index) {
                          final contact = _contacts[index];

                          return Card(
                            child: ListTile(
                              leading: const CircleAvatar(
                                child: Icon(Icons.person),
                              ),
                              title: Text(
                                contact.name,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              subtitle: Text(contact.phone),
                              trailing: PopupMenuButton<String>(
                                onSelected: (action) {
                                  if (action == 'edit') {
                                    _editContact(existing: contact);
                                  } else if (action == 'delete') {
                                    _deleteContact(contact);
                                  }
                                },
                                itemBuilder: (_) => const [
                                  PopupMenuItem(
                                    value: 'edit',
                                    child: Text('Edit'),
                                  ),
                                  PopupMenuItem(
                                    value: 'delete',
                                    child: Text('Delete'),
                                  ),
                                ],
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
