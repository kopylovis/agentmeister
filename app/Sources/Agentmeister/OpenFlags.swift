import Foundation

/// Какие флаги claude можно передать в просьбе открыть вкладку (Workspace.takeOpenRequests). Просьбу может прислать любая
/// программа этого пользователя, поэтому проходит только то, что защиту не ослабляет: форк, продолжение, модель, effort и
/// режим разрешений без обхода проверок. Промпт и Remote Control идут отдельными полями.
///
/// Это копия правила libexec/agentmeister/lib/launch_policy.py. Обе сверяются с tests/fixtures/launch_policy.json.
enum OpenFlags {
    private static let permissionModes: Set<String> = ["default", "acceptEdits", "auto", "plan"]
    private static let efforts: Set<String> = ["low", "medium", "high", "xhigh", "max"]

    /// Первый флаг, который передать нельзя. nil, если можно все.
    static func refused(_ flags: [String]) -> String? {
        var i = 0
        while i < flags.count {
            let value = i + 1 < flags.count ? flags[i + 1] : nil
            switch flags[i] {
            case "--fork-session", "--continue": i += 1
            case "--resume" where value?.wholeMatch(of: #/[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}/#) != nil: i += 2
            case "--permission-mode" where value.map(permissionModes.contains) == true: i += 2
            case "--effort" where value.map(efforts.contains) == true: i += 2
            case "--model" where value?.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._\[\]\-]{0,63}/#) != nil: i += 2
            default: return flags[i]
            }
        }
        return nil
    }
}
