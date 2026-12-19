import 'package:material_ui/material_ui.dart';

abstract final class AerKeys {
  static const ValueKey<String> connectionCenterPage =
      ValueKey<String>('connection_center_page');
  static const ValueKey<String> addProfileButton =
      ValueKey<String>('add_profile_button');
  static const ValueKey<String> quickConnectButton =
      ValueKey<String>('quick_connect_button');
  static const ValueKey<String> profileSearchField =
      ValueKey<String>('profile_search_field');
  static const ValueKey<String> importProfilesButton =
      ValueKey<String>('import_profiles_button');
  static const ValueKey<String> exportProfilesButton =
      ValueKey<String>('export_profiles_button');
  static const ValueKey<String> credentialVaultButton =
      ValueKey<String>('credential_vault_button');
  static const shortcutEditorButton = ValueKey<String>('shortcut_editor_button');
  static const shortcutEditorDialog = ValueKey<String>('shortcut_editor_dialog');
  static const shortcutEditorAddButton = ValueKey<String>('shortcut_editor_add');
  static const shortcutEditorAddDockButton =
      ValueKey<String>('shortcut_editor_add_dock');
  static const shortcutEditorAddDockRow2Button =
      ValueKey<String>('shortcut_editor_add_dock_row2');
  static const shortcutEditorSaveButton = ValueKey<String>('shortcut_editor_save');
  static const shortcutEditorCancelButton = ValueKey<String>('shortcut_editor_cancel');
  static const shortcutEditorResetButton = ValueKey<String>('shortcut_editor_reset');
  static const shortcutEditorDockRowsToggle =
      ValueKey<String>('shortcut_editor_dock_rows_toggle');
  static const shortcutItemDialog = ValueKey<String>('shortcut_item_dialog');
  static const shortcutItemLabel = ValueKey<String>('shortcut_item_label');
  static const shortcutItemMainKey = ValueKey<String>('shortcut_item_main_key');
  static const shortcutItemSaveButton = ValueKey<String>('shortcut_item_save');
  static const shortcutKeyPickerDialog = ValueKey<String>('shortcut_key_picker');

  static ValueKey<String> shortcutItemRow(String id) => ValueKey('shortcut_item_$id');
  static const ValueKey<String> adaptiveDialogCard =
      ValueKey<String>('adaptive_dialog_card');
  static const ValueKey<String> credentialVaultDialog =
      ValueKey<String>('credential_vault_dialog');
  static const ValueKey<String> credentialVaultAddButton =
      ValueKey<String>('credential_vault_add_button');
  static const ValueKey<String> credentialFormName =
      ValueKey<String>('credential_form_name');
  static const ValueKey<String> credentialFormUser =
      ValueKey<String>('credential_form_user');
  static const ValueKey<String> credentialFormDomain =
      ValueKey<String>('credential_form_domain');
  static const ValueKey<String> credentialFormSecret =
      ValueKey<String>('credential_form_secret');
  static const ValueKey<String> credentialFormNote =
      ValueKey<String>('credential_form_note');
  static const ValueKey<String> credentialFormSaveButton =
      ValueKey<String>('credential_form_save_button');
  static const ValueKey<String> profileFormCredentialSelector =
      ValueKey<String>('profile_form_credential_selector');
  static const ValueKey<String> quickConnectHistorySection =
      ValueKey<String>('quick_connect_history_section');
  static const ValueKey<String> quickConnectRememberPassword =
      ValueKey<String>('quick_connect_remember_password');

  static const ValueKey<String> profileFormName =
      ValueKey<String>('profile_form_name');
  static const ValueKey<String> profileFormHost =
      ValueKey<String>('profile_form_host');
  static const ValueKey<String> profileFormPort =
      ValueKey<String>('profile_form_port');
  static const ValueKey<String> profileFormUser =
      ValueKey<String>('profile_form_user');
  static const ValueKey<String> profileFormDomain =
      ValueKey<String>('profile_form_domain');
  static const ValueKey<String> profileFormPassword =
      ValueKey<String>('profile_form_password');
  static const ValueKey<String> profileFormSecurity =
      ValueKey<String>('profile_form_security');
  static const ValueKey<String> profileFormAudio =
      ValueKey<String>('profile_form_audio');
  static const ValueKey<String> profileFormInputMode =
      ValueKey<String>('profile_form_input_mode');
  static const ValueKey<String> profileFormStretchToFill =
      ValueKey<String>('profile_form_stretch_to_fill');
  static const ValueKey<String> profileFormNetworkAutoDetect =
      ValueKey<String>('profile_form_network_auto_detect');
  static const ValueKey<String> profileFormHardwareDecode =
      ValueKey<String>('profile_form_hardware_decode');
  static const ValueKey<String> profileFormFps =
      ValueKey<String>('profile_form_fps');
  static const ValueKey<String> profileFormBandwidth =
      ValueKey<String>('profile_form_bandwidth');
  static const ValueKey<String> profileFormBandwidthMbps =
      ValueKey<String>('profile_form_bandwidth_mbps');
  static const ValueKey<String> profileFormCustomFps =
      ValueKey<String>('profile_form_custom_fps');
  static const ValueKey<String> profileFormSave =
      ValueKey<String>('profile_form_save');

  static const ValueKey<String> certTrustDialog =
      ValueKey<String>('cert_trust_dialog');
  static const ValueKey<String> certTrustOnce =
      ValueKey<String>('cert_trust_once');
  static const ValueKey<String> certTrustAlways =
      ValueKey<String>('cert_trust_always');
  static const ValueKey<String> certReject = ValueKey<String>('cert_reject');
  static const ValueKey<String> authPromptDialog =
      ValueKey<String>('auth_prompt_dialog');
  static const ValueKey<String> authPromptSubmit =
      ValueKey<String>('auth_prompt_submit');

  static const ValueKey<String> sessionPage = ValueKey<String>('session_page');
  static const ValueKey<String> sessionCanvas =
      ValueKey<String>('session_canvas');
  static const ValueKey<String> commandBarPill =
      ValueKey<String>('command_bar_pill');
  static const ValueKey<String> commandBarDisconnect =
      ValueKey<String>('command_bar_disconnect');
  static const ValueKey<String> commandBarInputMode =
      ValueKey<String>('command_bar_input_mode');
  static const ValueKey<String> commandBarKeyboard =
      ValueKey<String>('command_bar_keyboard');
  static const ValueKey<String> commandBarMute =
      ValueKey<String>('command_bar_mute');
  static const ValueKey<String> commandBarZoomReset =
      ValueKey<String>('command_bar_zoom_reset');
  static const ValueKey<String> specialKeyBar =
      ValueKey<String>('special_key_bar');
  static const ValueKey<String> specialKeyBarKeyboardToggle =
      ValueKey<String>('special_key_bar_keyboard_toggle');
  static const ValueKey<String> specialKeyBarExpandToggle =
      ValueKey<String>('special_key_bar_expand_toggle');
  static const ValueKey<String> specialKeyBarStatsToggle =
      ValueKey<String>('special_key_bar_stats_toggle');
  static const ValueKey<String> specialKeyBarExpandedPanel =
      ValueKey<String>('special_key_bar_expanded_panel');
}
