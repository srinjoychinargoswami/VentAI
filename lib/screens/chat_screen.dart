import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../services/gemma_service.dart';
import '../theme/app_colors.dart';
import '../widgets/mood_selector.dart';
import '../widgets/chat_message_widget.dart';
import '../widgets/chat_sidebar.dart';
import '../widgets/app_footer.dart';
import '../widgets/private_message.dart';
import '../widgets/suggested_prompts_widget.dart';
import '../providers/conversation_provider.dart';
import '../utils/secure_logger.dart';
import 'legal_page.dart';
import 'breathing_exercise_screen.dart';
import 'unsupported_device_screen.dart';
import '../utils/device_memory.dart';
import '../utils/platform_utils.dart';
import '../services/linux_key_layer.dart';
import '../services/hive_database.dart';

class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key});

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final TextEditingController _messageController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  String? _selectedMood;
  bool _isWaitingForResponse = false;
  bool _sidebarVisible = true;
  // Reply text accumulated so far while the model streams tokens.
  final ValueNotifier<String> _streamingText = ValueNotifier<String>('');
  ConversationProvider? _conversationProvider; // subscribed provider, for dispose()
  bool _aiLoading = true; // model loading in background after first frame
  bool _insufficientMemory = false; // load-time memory backstop fired

  // Platform detection
  bool get _isLargeScreen => isTablet(context);
  
  @override
  void initState() {
    super.initState();

    // Initialize GemmaService for chat
    _initializeAI();

    // Load conversations when screen opens
    WidgetsBinding.instance.addPostFrameCallback((_) {
      context.read<ConversationProvider>().refresh();
      _maybeShowKeyfileNotice();
    });

    // Auto-scroll on message changes (React-style useEffect)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return; // disposed before the first frame: don't subscribe
      _conversationProvider = context.read<ConversationProvider>()
        ..addListener(_onMessagesChanged);
    });
  }

  /// Linux key-file layer only: tell the user once that protection is weaker.
  Future<void> _maybeShowKeyfileNotice() async {
    if (activeLinuxKeyLayer != LinuxKeyLayer.keyFile) return;
    if (HiveDatabase.preferenceBox.get(kLinuxKeyfileNoticeShownPref) == true) {
      return;
    }
    if (!mounted) return;
    await showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: AppColors.surface,
        title: const Text(
          'Weaker key protection',
          style: TextStyle(color: AppColors.textPrimary),
        ),
        content: const Text(
          'No system keyring was found, so the key that protects your chats '
          'is stored in a file in the app folder, readable only by your user '
          'account. This is weaker than keyring storage: anyone with access '
          'to your account files can read your chats.',
          style: TextStyle(color: AppColors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
    await HiveDatabase.preferenceBox.put(kLinuxKeyfileNoticeShownPref, true);
  }

  /// Called whenever messages change (auto-scroll trigger)
  void _onMessagesChanged() {
    _scrollToBottom();
  }

  /// Ensure GemmaService is initialized for inference
  Future<void> _initializeAI() async {
    try {
      await GemmaService().initialize();
      SecureLogger.debug('✅ GemmaService ready for chat');
      if (mounted && _insufficientMemory) setState(() => _insufficientMemory = false);
    } on InsufficientMemoryException catch (e) {
      // Backstop: show the unsupported screen rather than canned replies.
      SecureLogger.debug('🧠 Not enough memory to load model: $e');
      if (mounted) setState(() => _insufficientMemory = true);
    } catch (e) {
      SecureLogger.redacted('❌ Failed to initialize GemmaService: $e');
    } finally {
      if (mounted) setState(() => _aiLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_insufficientMemory) {
      return UnsupportedDeviceScreen(onTryAgain: _initializeAI);
    }

    SecureLogger.debug('📱 Building ChatScreen');
    final screenSize = MediaQuery.sizeOf(context);
    SecureLogger.debug('Screen size: ${screenSize.width} x ${screenSize.height}');

    final provider = context.read<ConversationProvider>();
    SecureLogger.silent('📊 ChatScreen Provider state:');
    SecureLogger.silent('  - conversationSessions: ${provider.conversationSessions.length}');
    SecureLogger.silent('  - activeConversationId: ${provider.activeConversationId}');

    // Determine if we should show sidebar (desktop layout)
    final showSidebar = isDesktop() || _isLargeScreen;

    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        child: Row(
          children: [
            // Sidebar (shown on desktop/tablet with toggle)
            if (showSidebar && _sidebarVisible)
              Consumer<ConversationProvider>(
                builder: (context, privacyProvider, _) {
                  return ChatSidebar(
                    onNewChat: () async {
                      await provider.createNewConversation();
                      setState(() {});
                      SecureLogger.debug('✨ New conversation created');
                    },
                    onClearAll: () => _showClearConversationsDialog(),
                    isPrivacyMode: privacyProvider.isPrivacyMode,
                  );
                },
              ),

            // Main chat area
            Expanded(
              child: GestureDetector(
                onTap: () {
                  FocusScope.of(context).unfocus();
                },
                child: Column(
                  children: [
                  // CUSTOM FIXED HEADER (pinned, can't be overlapped by messages)
                  Consumer<ConversationProvider>(
                    builder: (context, provider, _) {
                      final hasMessages = provider.activeConversation?.messages.isNotEmpty ?? false;
                      return Container(
                        height: 64,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        decoration: BoxDecoration(
                          color: AppColors.background,
                          border: Border(
                            bottom: BorderSide(
                              color: const Color(0xFF94A3B8).withOpacity(0.3),
                              width: 1,
                            ),
                          ),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            // LEFT: Sidebar toggle or spacer
                            if (showSidebar)
                              IconButton(
                                icon: Icon(
                                  _sidebarVisible ? Icons.chevron_left : Icons.menu,
                                  size: isMobilePhone(context) ? 18 : 24,
                                  color: AppColors.primary,
                                ),
                                iconSize: isMobilePhone(context) ? 18 : 24,
                                padding: EdgeInsets.symmetric(horizontal: isMobilePhone(context) ? 4 : 8),
                                onPressed: () {
                                  setState(() {
                                    _sidebarVisible = !_sidebarVisible;
                                  });
                                },
                                tooltip: _sidebarVisible ? 'Hide sidebar' : 'Show sidebar',
                              )
                            else
                              Consumer<ConversationProvider>(
                                builder: (context, provider, _) {
                                  return IconButton(
                                    icon: Stack(
                                      children: [
                                        Icon(Icons.menu,
                                          size: isMobilePhone(context) ? 18 : 24,
                                          color: AppColors.primary),
                                        if (provider.conversationSessions.length > 1)
                                          Positioned(
                                            right: 0,
                                            top: 0,
                                            child: Container(
                                              padding: const EdgeInsets.all(2),
                                              decoration: BoxDecoration(
                                                color: AppColors.error,
                                                borderRadius: BorderRadius.circular(8),
                                              ),
                                              constraints: const BoxConstraints(
                                                minWidth: 16,
                                                minHeight: 16,
                                              ),
                                              child: Text(
                                                '${provider.conversationSessions.length}',
                                                style: const TextStyle(
                                                  color: AppColors.textPrimary,
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.bold,
                                                ),
                                                textAlign: TextAlign.center,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                    iconSize: isMobilePhone(context) ? 18 : 24,
                                    padding: EdgeInsets.symmetric(horizontal: isMobilePhone(context) ? 4 : 8),
                                    onPressed: () => _showConversationDrawer(),
                                    tooltip: 'View conversations',
                                  );
                                },
                              ),

                            // CENTER: Title (centered, sized for mobile)
                            Expanded(
                              child: Center(
                                child: PrivateMessage(
                                  isPrivacy: provider.isPrivacyMode,
                                  itemId: 'chat-title',  // Unique ID for title
                                  child: Text(
                                    provider.activeConversation?.title ?? 'VentAI',
                                    style: TextStyle(
                                      fontSize: isMobilePhone(context) ? 18 : 16,
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.textPrimary,
                                    ),
                                  ),
                                ),
                              ),
                            ),

                            // RIGHT: Action buttons
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                // 🧘 Calm button (4-7-8 breathing)
                                IconButton(
                                  icon: Text(
                                    '🧘',
                                    style: TextStyle(
                                      fontSize: isMobilePhone(context) ? 16 : 20,
                                      color: AppColors.primary,
                                    ),
                                  ),
                                  iconSize: isMobilePhone(context) ? 16 : 20,
                                  padding: EdgeInsets.symmetric(horizontal: isMobilePhone(context) ? 4 : 8),
                                  onPressed: () {
                                    showDialog(
                                      context: context,
                                      builder: (BuildContext context) => const BreathingExerciseScreen(),
                                    );
                                  },
                                  tooltip: 'Calm Breathing Exercise (4-7-8)',
                                ),

                                // 👁️ Privacy Mode button
                                Container(
                                  margin: EdgeInsets.symmetric(horizontal: isMobilePhone(context) ? 2 : 4),
                                  decoration: BoxDecoration(
                                    color: provider.isPrivacyMode
                                      ? const Color(0xFFFEF3C7)
                                      : Colors.transparent,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: IconButton(
                                    icon: Text(
                                      provider.isPrivacyMode ? '👁️‍🗨️' : '👁️',
                                      style: TextStyle(
                                        fontSize: isMobilePhone(context) ? 16 : 20,
                                        color: provider.isPrivacyMode
                                          ? const Color(0xFF92400E)
                                          : const Color(0xFF666666),
                                      ),
                                    ),
                                    iconSize: isMobilePhone(context) ? 16 : 20,
                                    padding: EdgeInsets.symmetric(horizontal: isMobilePhone(context) ? 4 : 8),
                                    onPressed: () {
                                      provider.togglePrivacyMode();
                                    },
                                    tooltip: provider.isPrivacyMode
                                      ? "Privacy Mode ON (Text hidden)"
                                      : "Enable Privacy Mode",
                                  ),
                                ),

                                // ℹ️ Info button
                                IconButton(
                                  icon: Text(
                                    'ℹ️',
                                    style: TextStyle(
                                      fontSize: isMobilePhone(context) ? 16 : 20,
                                      color: AppColors.primary,
                                    ),
                                  ),
                                  iconSize: isMobilePhone(context) ? 16 : 20,
                                  padding: EdgeInsets.symmetric(horizontal: isMobilePhone(context) ? 4 : 8),
                                  onPressed: () {
                                    Navigator.push(
                                      context,
                                      MaterialPageRoute(
                                        builder: (context) => const LegalPage(),
                                      ),
                                    );
                                  },
                                  tooltip: 'Privacy Policy & Disclaimers',
                                ),

                                // 🚨 Crisis button
                                IconButton(
                                  icon: Text(
                                    '🚨',
                                    style: TextStyle(
                                      fontSize: isMobilePhone(context) ? 18 : 24,
                                      color: AppColors.error,
                                    ),
                                  ),
                                  iconSize: isMobilePhone(context) ? 18 : 24,
                                  padding: EdgeInsets.symmetric(horizontal: isMobilePhone(context) ? 4 : 8),
                                  onPressed: () => _showCrisisResourcesDialog(),
                                  tooltip: 'Crisis Resources & Help',
                                ),

                                // Delete button (only when sidebar hidden)
                                if (!showSidebar)
                                  IconButton(
                                    icon: const Icon(Icons.delete_outline, color: AppColors.error),
                                    iconSize: isMobilePhone(context) ? 18 : 24,
                                    padding: EdgeInsets.symmetric(horizontal: isMobilePhone(context) ? 4 : 8),
                                    onPressed: () => _showClearConversationsDialog(),
                                    tooltip: 'Clear all conversations',
                                  ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),

                  // Chat messages - Display active conversation's messages
                  Expanded(
                    child: Consumer<ConversationProvider>(
                      builder: (context, provider, child) {
                        SecureLogger.silent('📨 Active conversation: ${provider.activeConversation?.title}');
                        SecureLogger.silent('📊 Messages count: ${provider.activeConversation?.messages.length ?? 0}');

                  // Handle empty state and errors
                        if (provider.isLoading) {
                          return const Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                CircularProgressIndicator(),
                                SizedBox(height: 16),
                                Text('Loading conversations...'),
                              ],
                            ),
                          );
                        }

                        if (provider.lastErrorMessage.isNotEmpty) {
                          return Center(
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.error_outline,
                                  size: 48,
                                  color: AppColors.error.withOpacity(0.7),
                                ),
                                const SizedBox(height: 16),
                                Text(
                                  'Error: ${provider.lastErrorMessage}',
                                  textAlign: TextAlign.center,
                                  style: const TextStyle(color: AppColors.error),
                                ),
                                const SizedBox(height: 16),
                                ElevatedButton(
                                  onPressed: () {
                                    provider.clearError();
                                    provider.refresh();
                                  },
                                  child: const Text('Retry'),
                                ),
                              ],
                            ),
                          );
                        }

                        // Show active conversation's messages
                        final messages = provider.activeConversation?.messages ?? [];
                        SecureLogger.debug('🎯 Rendering ${messages.length} messages from active conversation');

                        if (messages.isEmpty && !_isWaitingForResponse) {
                          return Scrollbar(
                            controller: _scrollController,
                            thumbVisibility: true,
                            thickness: 8,
                            radius: const Radius.circular(4),
                            child: SingleChildScrollView(
                              controller: _scrollController,
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.start,
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: [
                                  const SizedBox(height: 24),
                                  // Icon section: 96x96 circle with bulb
                                  Container(
                                    width: 96,
                                    height: 96,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: AppColors.primary.withOpacity(0.1),
                                    ),
                                    child: const Center(
                                      child: Text(
                                        '💡',
                                        style: TextStyle(fontSize: 64),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 24),

                                  // Text section with max-width 512
                                  Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 16),
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(maxWidth: 512),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.center,
                                        children: [
                                          // Title: "Welcome to Vent AI" with "Vent AI" in indigo
                                          RichText(
                                            textAlign: TextAlign.center,
                                            text: const TextSpan(
                                              children: [
                                                TextSpan(
                                                  text: 'Welcome to ',
                                                  style: TextStyle(
                                                    fontSize: 24,
                                                    fontWeight: FontWeight.bold,
                                                    color: AppColors.textPrimary,
                                                    letterSpacing: -0.02,
                                                  ),
                                                ),
                                                TextSpan(
                                                  text: 'Vent AI',
                                                  style: TextStyle(
                                                    fontSize: 24,
                                                    fontWeight: FontWeight.bold,
                                                    color: AppColors.primary,
                                                    letterSpacing: -0.02,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          const SizedBox(height: 16),

                                          // Body paragraphs
                                          const Text(
                                            "I'm your AI emotional support companion. Share what's on your mind, and I'll respond with empathy and understanding.",
                                            style: TextStyle(
                                              fontSize: 12,
                                              height: 1.5,
                                              color: AppColors.textSecondary,
                                            ),
                                            textAlign: TextAlign.center,
                                          ),
                                          const SizedBox(height: 12),

                                          // White paragraph (on-device)
                                          const Text(
                                            '100% on-device. Your data stays private and secure.',
                                            style: TextStyle(
                                              fontSize: 12,
                                              height: 1.5,
                                              color: AppColors.textPrimary,
                                              fontWeight: FontWeight.w500,
                                            ),
                                            textAlign: TextAlign.center,
                                          ),
                                          const SizedBox(height: 12),

                                          // Important disclaimer paragraph
                                          const Text(
                                            "I'm not a substitute for professional mental health care. If you need urgent help, please reach out to local services or crisis hotlines.",
                                            style: TextStyle(
                                              fontSize: 12,
                                              height: 1.5,
                                              color: AppColors.textTertiary,
                                            ),
                                            textAlign: TextAlign.center,
                                          ),
                                          const SizedBox(height: 12),

                                          // Crisis resources paragraph
                                          const Text(
                                            'If you\'re in crisis, you can:\n'
                                            '• Tap the 🚨 Crisis Resources button above\n'
                                            '• Tap the 🧘 Calm button for a guided 4-7-8 breathing exercise anytime you need to reset\n'
                                            '• Type "emergency services [your country]" in chat',
                                            style: TextStyle(
                                              fontSize: 12,
                                              height: 1.5,
                                              color: AppColors.textTertiary,
                                            ),
                                            textAlign: TextAlign.center,
                                          ),
                                          const SizedBox(height: 16),

                                          // Privacy policy note (smaller)
                                          const Text(
                                            'Tap the ℹ️ button to view our Privacy Policy and Disclaimers',
                                            style: TextStyle(
                                              fontSize: 11,
                                              height: 1.4,
                                              color: AppColors.textTertiary,
                                            ),
                                            textAlign: TextAlign.center,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 32),

                                  // Suggested prompts widget
                                  SuggestedPromptsWidget(
                                    onPromptTap: _sendMessage,
                                  ),
                                  const SizedBox(height: 24),
                                ],
                              ),
                            ),
                          );
                        }

                        return GestureDetector(
                          onTap: () {
                            FocusScope.of(context).unfocus();
                          },
                          child: Scrollbar(
                            controller: _scrollController,
                            thumbVisibility: true,
                            thickness: 8,
                            radius: const Radius.circular(4),
                            child: ListView.builder(
                              controller: _scrollController,
                              reverse: true,
                              itemCount: messages.length + (_isWaitingForResponse ? 1 : 0),
                              itemBuilder: (context, index) {
                              // Show thinking bubble at the top (first item when reversed)
                              if (_isWaitingForResponse && index == 0) {
                                return Align(
                                  alignment: Alignment.centerLeft,
                                  child: Container(
                                    margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                                    decoration: BoxDecoration(
                                      color: Theme.of(context).colorScheme.surfaceVariant,
                                      borderRadius: const BorderRadius.only(
                                        topLeft: Radius.circular(4),
                                        topRight: Radius.circular(20),
                                        bottomLeft: Radius.circular(20),
                                        bottomRight: Radius.circular(20),
                                      ),
                                    ),
                                    child: ValueListenableBuilder<String>(
                                      valueListenable: _streamingText,
                                      builder: (context, text, _) {
                                        if (text.isNotEmpty) {
                                          // Streamed tokens; the trailing bar is the typing indicator.
                                          return ConstrainedBox(
                                            constraints: BoxConstraints(
                                              maxWidth: math.min(600.0, MediaQuery.sizeOf(context).width * 0.9),
                                            ),
                                            child: Text(
                                              '$text\u258D',
                                              style: TextStyle(
                                                color: Theme.of(context).colorScheme.onSurface,
                                                height: 1.4,
                                              ),
                                            ),
                                          );
                                        }
                                        return Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            SizedBox(
                                              width: 20,
                                              height: 20,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                valueColor: AlwaysStoppedAnimation(
                                                  Theme.of(context).colorScheme.primary,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            Text(
                                              'Thinking...',
                                              style: TextStyle(
                                                color: Theme.of(context).colorScheme.onSurfaceVariant,
                                                fontStyle: FontStyle.italic,
                                              ),
                                            ),
                                          ],
                                        );
                                      },
                                    ),
                                  ),
                                );
                              }

                              final message = messages[messages.length - 1 - (_isWaitingForResponse ? index - 1 : index)];
                              return ChatMessageWidget(
                                content: message.content,
                                isUserMessage: message.role == 'user',
                                // Phase 2: regenerate is not implemented yet.
                                // onRegenerate: () {
                                //   // TODO: Regenerate last AI message
                                // },
                                onDelete: () async {
                                  await provider.deleteMessageFromSession(message.id);
                                },
                                isPrivacyMode: provider.isPrivacyMode,
                              );
                              },
                            ),
                          ),
                        );
                      },
                    ),
                  ),

                  // Message input (text only)
                  _buildMessageInput(),
                  // Footer (hidden on mobile when keyboard is visible)
                  if (!(isMobileOS() && MediaQuery.viewInsetsOf(context).bottom > 0))
                    const AppFooter(),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Build text message input widget
  Widget _buildMessageInput() {
    return Consumer<ConversationProvider>(
      builder: (context, provider, child) {
        final isSending = provider.isSendingMessage;
        final topPadding = isMobilePhone(context) ? 3 : 8;
        final horizontalPadding = isMobilePhone(context) ? 4 : 12;
        final bottomPadding = isMobilePhone(context) ? 3 : 12;

        return Container(
          padding: EdgeInsets.only(top: topPadding.toDouble(), left: horizontalPadding.toDouble(), right: horizontalPadding.toDouble(), bottom: bottomPadding.toDouble()),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.bottomCenter,
              end: Alignment.topCenter,
              colors: [
                AppColors.background,
                AppColors.background.withOpacity(0.8),
                Colors.transparent,
              ],
            ),
          ),
          child: Container(
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(20),
              border: Border(
                top: BorderSide(
                  color: Color(0xFF94A3B8).withOpacity(0.2),
                  width: 1,
                ),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Shown while the on-device model loads after launch
                if (_aiLoading)
                  const Padding(
                    padding: EdgeInsets.only(top: 6, bottom: 2),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        SizedBox(width: 8),
                        Text(
                          'Preparing AI…',
                          style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
                        ),
                      ],
                    ),
                  ),

                // Progress indicator while sending
                if (isSending)
                  const Padding(
                    padding: EdgeInsets.only(top: 4),
                    child: LinearProgressIndicator(minHeight: 2),
                  ),

                // Mood selector (smaller on mobile)
                Padding(
                  padding: EdgeInsets.only(left: 4, right: 4, top: isMobilePhone(context) ? 1 : 4, bottom: isMobilePhone(context) ? 1 : 4),
                  child: MoodSelector(
                    selectedMood: _selectedMood,
                    onMoodSelected: (mood) => setState(() => _selectedMood = mood),
                    isMobile: isMobilePhone(context),
                  ),
                ),

                // Text input (2 lines max on mobile for compactness)
                Padding(
                  padding: EdgeInsets.only(left: 6, right: 6, top: isMobilePhone(context) ? 1 : 6),
                  child: TextField(
                    controller: _messageController,
                    decoration: InputDecoration(
                      hintText: isSending
                        ? 'Generating response...'
                        : 'Share what\'s on your mind...',
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      filled: false,
                      contentPadding: EdgeInsets.zero,
                      isDense: true,
                    ),
                    minLines: 1,
                    maxLines: isMobilePhone(context) ? 2 : 5,
                    maxLength: 4000,
                    textCapitalization: TextCapitalization.sentences,
                    enabled: !isSending,
                    onChanged: (value) => setState(() {}),
                    onSubmitted: (_) => _sendMessage(),
                    style: TextStyle(
                      fontSize: isMobilePhone(context) ? 13 : 15,
                      color: AppColors.textPrimary,
                      height: 1.2,
                    ),
                  ),
                ),

                // Bottom action area (character count + send button)
                Padding(
                  padding: EdgeInsets.only(left: 6, right: 6, top: isMobilePhone(context) ? 1 : 4, bottom: isMobilePhone(context) ? 2 : 6),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      // Character count (shows at 3000+)
                      if (_messageController.text.length > 3000)
                        Text(
                          '${_messageController.text.length}/4000',
                          style: const TextStyle(
                            fontSize: 7.5,
                            color: AppColors.textTertiary,
                          ),
                        )
                      else
                        const SizedBox(width: 0),

                      // Send button (smaller on mobile)
                      Container(
                        width: isMobilePhone(context) ? 24 : 32,
                        height: isMobilePhone(context) ? 24 : 32,
                        decoration: const BoxDecoration(
                          color: AppColors.primary,
                          shape: BoxShape.circle,
                        ),
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            onTap: isSending ? null : _sendMessage,
                            customBorder: const CircleBorder(),
                            child: Center(
                              child: isSending
                                  ? SizedBox(
                                      width: 12,
                                      height: 12,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 1.5,
                                        valueColor: AlwaysStoppedAnimation(
                                          Theme.of(context).colorScheme.onPrimary,
                                        ),
                                      ),
                                    )
                                  : Icon(
                                      Icons.send,
                                      size: isMobilePhone(context) ? 10 : 16,
                                      color: AppColors.textOnPrimary,
                                    ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Send message and get AI response
  Future<void> _sendMessage([String? prompt]) async {
    final message = prompt ?? _messageController.text.trim();
    if (message.isEmpty) return;

    final provider = context.read<ConversationProvider>();

    // Ensure active conversation exists
    if (provider.activeConversationId == null) {
      SecureLogger.debug('❌ No active conversation - creating new one');
      await provider.createNewConversation();
    }

    // Prevent multiple simultaneous operations
    if (_isWaitingForResponse) return;

    try {
      SecureLogger.silent('📤 Sending message to active conversation: ${provider.activeConversation?.title}');

      // Clear input immediately for better UX
      _messageController.clear();

      // Capture mood before clearing it
      final messageMood = _selectedMood;

      // Add user message to active conversation with mood
      await provider.addMessageToSession('user', message, mood: messageMood);
      SecureLogger.debug('✅ User message added with mood: $messageMood');

      // Set loading state to show thinking bubble
      setState(() {
        _isWaitingForResponse = true;
        _selectedMood = null;
      });

      SecureLogger.debug('⏳ Showing thinking bubble - waiting for AI response...');

      // Generate AI response - this waits for the COMPLETE response (mood-aware)
      final response = await _streamAiResponse(message, messageMood);
      SecureLogger.debug('✅ AI response received: ${response.length} chars');

      // Save the complete response once streaming has finished
      await provider.addMessageToSession('assistant', response);
      SecureLogger.debug('✅ AI message added to conversation');

      // Swap the streaming bubble for the saved message in one frame
      _streamingText.value = '';
      setState(() {
        _isWaitingForResponse = false;
      });

      // Scroll to bottom
      _scrollToBottom();

    } catch (e) {
      SecureLogger.redacted('❌ Error sending message: $e');

      // Restore message if there was an error
      _messageController.text = message;

      // Hide loading state
      _streamingText.value = '';
      setState(() {
        _isWaitingForResponse = false;
      });

      // Enhanced error feedback
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Failed to send message',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 4),
                Text(
                  e.toString().length > 60
                    ? "${e.toString().substring(0, 60)}..."
                    : e.toString(),
                  style: const TextStyle(fontSize: 12),
                ),
              ],
            ),
            backgroundColor: AppColors.error,
            duration: const Duration(seconds: 4),
            action: SnackBarAction(
              label: 'Retry',
              textColor: AppColors.textPrimary,
              onPressed: () => _sendMessage(),
            ),
          ),
        );
      }
    }
  }

  /// Scroll to bottom of chat (newest message)
  /// Consume the token stream, repainting at most ~20 times a second so the
  /// UI thread is never flooded. Returns the full reply (or the same gentle
  /// fallback the non-streaming path used if generation fails before any text).
  Future<String> _streamAiResponse(String message, String? mood) async {
    const fallback = 'I hear you. I\'m here to support you. Could you tell me more?';
    final buffer = StringBuffer();
    final clock = Stopwatch()..start();
    var lastPaint = 0;

    try {
      await for (final token in GemmaService().streamEmotionalResponse(message, mood: mood)) {
        buffer.write(token);
        if (!mounted) break;
        if (clock.elapsedMilliseconds - lastPaint >= 50) {
          lastPaint = clock.elapsedMilliseconds;
          _streamingText.value = buffer.toString();
        }
      }
    } catch (e) {
      SecureLogger.redacted('❌ Streaming failed: $e');
      if (buffer.isEmpty) return fallback;
    }

    _streamingText.value = buffer.toString();
    final text = buffer.toString().trim();
    return text.isEmpty ? 'I hear you. I\'m here to listen.' : text;
  }

  void _scrollToBottom() {
    if (!mounted) return;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients && mounted) {
        try {
          _scrollController.animateTo(
            0.0,
            duration: const Duration(milliseconds: 400),
            curve: Curves.easeOutCubic,
          );
        } catch (e) {
          debugPrint('Scroll error: $e');
          try {
            _scrollController.jumpTo(0.0);
          } catch (jumpError) {
            debugPrint('Jump scroll also failed: $jumpError');
          }
        }
      }
    });
  }

  /// Show crisis resources dialog
  void _showCrisisResourcesDialog() {
    showDialog(
      context: context,
      builder: (BuildContext context) {
        return AlertDialog(
          constraints: const BoxConstraints(maxWidth: 500),
          insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
          backgroundColor: AppColors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(
              color: Color(0xFF94A3B8).withOpacity(0.3),
              width: 1,
            ),
          ),
          title: Row(
            children: const [
              Icon(Icons.emergency, color: AppColors.error, size: 24),
              SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Crisis Resources & Help',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: const [
                Text(
                  'IF YOU\'RE IN CRISIS:',
                  style: TextStyle(
                    color: AppColors.error,
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                SizedBox(height: 12),
                Text(
                  '🇺🇸 USA:\n'
                  '• Call 988 (Suicide & Crisis Lifeline)\n'
                  '• Text HOME to 741741 (Crisis Text Line)\n'
                  '• Call 911 for emergencies',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 13,
                    height: 1.6,
                  ),
                ),
                SizedBox(height: 16),
                Text(
                  'FIND HELP IN YOUR COUNTRY:',
                  style: TextStyle(
                    color: AppColors.success,
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                SizedBox(height: 8),
                Text(
                  'Type in chat: "emergency services [country name]"\n\n'
                  'Examples:\n'
                  '• "emergency services Canada"\n'
                  '• "emergency services UK"\n'
                  '• "emergency services Australia"',
                  style: TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 13,
                    height: 1.6,
                  ),
                ),
                SizedBox(height: 16),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text(
                'Close',
                style: TextStyle(color: AppColors.textSecondary),
              ),
            ),
          ],
        );
      },
    );
  }

  /// Show dialog to clear all conversations
  void _showClearConversationsDialog() {
    showDialog(
      context: context,
      builder: (BuildContext context) {
        return AlertDialog(
          constraints: const BoxConstraints(maxWidth: 500),
          insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
          backgroundColor: AppColors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(
              color: Color(0xFF94A3B8).withOpacity(0.3),
              width: 1,
            ),
          ),
          title: Row(
            children: const [
              Icon(Icons.warning_amber_rounded, color: AppColors.warning, size: 24),
              SizedBox(width: 12),
              Expanded(
                child: Text(
                  'Clear All Conversations',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: const [
                Text(
                  'This will permanently delete all your conversations including:\n\n'
                  '• All text messages and AI responses\n'
                  '• Mood selections and conversation history\n\n'
                  'This action cannot be undone.\n\n'
                  'Are you sure you want to continue?',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 14,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text(
                'Cancel',
                style: TextStyle(color: AppColors.textSecondary),
              ),
            ),
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
                _clearAllConversations();
              },
              style: TextButton.styleFrom(foregroundColor: AppColors.error),
              child: const Text('Clear All'),
            ),
          ],
        );
      },
    );
  }

  /// Clear all conversations
  Future<void> _clearAllConversations() async {
    try {
      await context.read<ConversationProvider>().clearAllConversationsCompletely();

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Row(
              children: [
                Icon(Icons.check_circle, color: AppColors.textPrimary),
                SizedBox(width: 8),
                Expanded(
                  child: Text('All conversations cleared successfully'),
                ),
              ],
            ),
            backgroundColor: AppColors.success,
            duration: const Duration(seconds: 3),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      debugPrint('Error clearing conversations: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Failed to clear conversations',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 4),
                Text(
                  e.toString(),
                  style: const TextStyle(fontSize: 12),
                ),
              ],
            ),
            backgroundColor: AppColors.error,
            duration: const Duration(seconds: 4),
            action: SnackBarAction(
              label: 'Retry',
              textColor: AppColors.textPrimary,
              onPressed: () => _clearAllConversations(),
            ),
          ),
        );
      }
    }
  }

  /// Show conversation list drawer
  void _showConversationDrawer() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 600),
      builder: (BuildContext context) {
        return Consumer<ConversationProvider>(
          builder: (context, provider, _) {
            debugPrint('🗂️ Showing conversations: ${provider.conversationSessions.length}');
            debugPrint('📌 Current active: ${provider.activeConversationId}');

            // Bottom inset keeps the last item clear of the iPhone/iPad home
            // indicator and the Android navigation bar (0 on desktop).
            return Container(
              padding: EdgeInsets.fromLTRB(
                16, 16, 16, 16 + MediaQuery.paddingOf(context).bottom,
              ),
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.8,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'Conversations',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Row(
                        children: [
                          SizedBox(
                            height: 36,
                            child: ElevatedButton.icon(
                              onPressed: () async {
                                await provider.createNewConversation();
                                setState(() {});
                                Navigator.pop(context);
                                SecureLogger.debug('✨ New conversation created');
                              },
                              icon: const Icon(Icons.add, size: 16),
                              label: const Text(
                                'New',
                                style: TextStyle(fontSize: 12),
                              ),
                              style: ElevatedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          SizedBox(
                            height: 36,
                            child: ElevatedButton.icon(
                              onPressed: () {
                                // Show confirmation before deleting all
                                showDialog(
                                  context: context,
                                  builder: (dialogContext) => AlertDialog(
                                    constraints: const BoxConstraints(maxWidth: 500),
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(16),
                                      side: BorderSide(
                                        color: Color(0xFF94A3B8).withOpacity(0.3),
                                        width: 1,
                                      ),
                                    ),
                                    backgroundColor: AppColors.surface,
                                    title: const Text('Delete All Conversations?'),
                                    content: const Text(
                                      'This will permanently delete all conversations and messages. This cannot be undone.',
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () => Navigator.pop(dialogContext),
                                        child: const Text('Cancel'),
                                      ),
                                      TextButton(
                                        onPressed: () {
                                          Navigator.pop(dialogContext);
                                          provider.deleteAllConversationSessions();
                                          Navigator.pop(context);
                                          debugPrint('🗑️ All conversations deleted');
                                          ScaffoldMessenger.of(context).showSnackBar(
                                            SnackBar(
                                              content: const Row(
                                                children: [
                                                  const Icon(Icons.check_circle, color: AppColors.textPrimary),
                                                  SizedBox(width: 8),
                                                  Text('All conversations cleared'),
                                                ],
                                              ),
                                              backgroundColor: AppColors.success,
                                              duration: const Duration(seconds: 2),
                                            ),
                                          );
                                        },
                                        style: TextButton.styleFrom(
                                          foregroundColor: AppColors.error,
                                        ),
                                        child: const Text('Delete All'),
                                      ),
                                    ],
                                  ),
                                );
                              },
                              icon: const Icon(Icons.delete_sweep, size: 16),
                              label: const Text(
                                'Clear All',
                                style: TextStyle(fontSize: 12),
                              ),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: AppColors.error,
                                foregroundColor: AppColors.textPrimary,
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Expanded(
                    child: provider.conversationSessions.isEmpty
                      ? const Center(
                          child: Text('No conversations yet'),
                        )
                      : ListView.builder(
                          itemCount: provider.conversationSessions.length,
                          itemBuilder: (context, index) {
                            final conv = provider.conversationSessions[index];
                            final isActive = conv.id == provider.activeConversationId;

                            return ListTile(
                              selected: isActive,
                              selectedTileColor: AppColors.primary.withOpacity(0.15),
                              title: Text(
                                conv.title,
                                style: TextStyle(
                                  fontWeight: isActive
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                                  fontSize: isActive ? 16 : 14,
                                ),
                              ),
                              subtitle: Text(
                                '${conv.messages.length} messages • ${conv.createdAt.toString().split('.')[0]}',
                                style: const TextStyle(fontSize: 12),
                              ),
                              leading: isActive
                                ? const Icon(Icons.check_circle, color: AppColors.primary)
                                : const Icon(Icons.chat_bubble_outline),
                              onTap: () {
                                debugPrint('🔄 Switching to: ${conv.id}');
                                provider.switchConversation(conv.id);
                                setState(() {}); // Force UI update
                                Navigator.pop(context);
                                debugPrint('✅ Switched to: ${conv.title} (${conv.messages.length} messages)');
                              },
                              trailing: IconButton(
                                icon: const Icon(Icons.delete, color: AppColors.error),
                                onPressed: () async {
                                  debugPrint('🗑️ Deleting: ${conv.title}');
                                  await provider.deleteConversationSession(conv.id);
                                  Navigator.pop(context);
                                  debugPrint('✅ Deleted: ${conv.title}');
                                  // Reopen drawer to show updated list
                                  Future.delayed(const Duration(milliseconds: 500), () {
                                    if (mounted) _showConversationDrawer();
                                  });
                                },
                              ),
                            );
                          },
                        ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  @override
  void dispose() {
    _streamingText.dispose();
    _messageController.dispose();
    _scrollController.dispose();
    // Remove auto-scroll listener via the cached reference; context lookups
    // are unsafe once the element is deactivated.
    _conversationProvider?.removeListener(_onMessagesChanged);
    super.dispose();
  }
}