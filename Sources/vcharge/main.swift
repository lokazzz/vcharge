import Foundation
import VibeChargeCLI

exit(await VCharge.run(arguments: Array(CommandLine.arguments.dropFirst())))
