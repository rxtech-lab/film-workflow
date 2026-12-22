import Darwin
import FilmCore

let result = await FilmCoreCommand.run(Array(CommandLine.arguments.dropFirst()))
exit(result)
