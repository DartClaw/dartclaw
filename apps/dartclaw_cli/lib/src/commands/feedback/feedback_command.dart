import 'package:args/command_runner.dart';

import 'feedback_list_command.dart';

class FeedbackCommand extends Command<void> {
  new() {
    addSubcommand(FeedbackListCommand());
  }

  @override
  String get name => 'feedback';

  @override
  String get description => 'Review feedback commands';
}
