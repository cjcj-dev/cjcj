package cjcj::lex

extend Lexer {
    internal func LookupKeyword(word: String): TokenKind {
        return match (word.size) {
            case 1 =>
                match (word[0]) {
                    case b'!' => TokenKind.NOT
                    case b'#' => TokenKind.HASH
                    case b'$' => TokenKind.DOLLAR
                    case b'%' => TokenKind.MOD
                    case b'&' => TokenKind.BITAND
                    case b'(' => TokenKind.LPAREN
                    case b')' => TokenKind.RPAREN
                    case b'*' => TokenKind.MUL
                    case b'+' => TokenKind.ADD
                    case b',' => TokenKind.COMMA
                    case b'-' => TokenKind.SUB
                    case b'.' => TokenKind.DOT
                    case b'/' => TokenKind.DIV
                    case b':' => TokenKind.COLON
                    case b';' => TokenKind.SEMI
                    case b'<' => TokenKind.LT
                    case b'=' => TokenKind.ASSIGN
                    case b'>' => TokenKind.GT
                    case b'?' => TokenKind.QUEST
                    case b'@' => TokenKind.AT
                    case b'[' => TokenKind.LSQUARE
                    case b']' => TokenKind.RSQUARE
                    case b'^' => TokenKind.BITXOR
                    case b'_' => TokenKind.WILDCARD
                    case b'{' => TokenKind.LCURL
                    case b'|' => TokenKind.BITOR
                    case b'}' => TokenKind.RCURL
                    case b'~' => TokenKind.BITNOT
                    case _ => TokenKind.IDENTIFIER
                }
            case 2 =>
                match (word[0]) {
                    case b'!' where word == "!=" => TokenKind.NOTEQ
                    case b'%' where word == "%=" => TokenKind.MOD_ASSIGN
                    case b'&' =>
                        match (word) {
                            case "&&" => TokenKind.AND
                            case "&=" => TokenKind.BITAND_ASSIGN
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'*' =>
                        match (word) {
                            case "**" => TokenKind.EXP
                            case "*=" => TokenKind.MUL_ASSIGN
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'+' =>
                        match (word) {
                            case "++" => TokenKind.INCR
                            case "+=" => TokenKind.ADD_ASSIGN
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'-' =>
                        match (word) {
                            case "--" => TokenKind.DECR
                            case "-=" => TokenKind.SUB_ASSIGN
                            case "->" => TokenKind.ARROW
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'.' where word == ".." => TokenKind.RANGEOP
                    case b'/' where word == "/=" => TokenKind.DIV_ASSIGN
                    case b':' where word == "::" => TokenKind.DOUBLE_COLON
                    case b'<' =>
                        match (word) {
                            case "<-" => TokenKind.BACKARROW
                            case "<:" => TokenKind.UPPERBOUND
                            case "<<" => TokenKind.LSHIFT
                            case "<=" => TokenKind.LE
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'=' =>
                        match (word) {
                            case "==" => TokenKind.EQUAL
                            case "=>" => TokenKind.DOUBLE_ARROW
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'>' =>
                        match (word) {
                            case ">=" => TokenKind.GE
                            case ">>" => TokenKind.RSHIFT
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'?' where word == "??" => TokenKind.COALESCING
                    case b'@' where word == "@!" => TokenKind.AT_EXCL
                    case b'^' where word == "^=" => TokenKind.BITXOR_ASSIGN
                    case b'a' where word == "as" => TokenKind.AS
                    case b'd' where word == "do" => TokenKind.DO
                    case b'i' =>
                        match (word) {
                            case "if" => TokenKind.IF
                            case "in" => TokenKind.IN
                            case "is" => TokenKind.IS
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'|' =>
                        match (word) {
                            case "|=" => TokenKind.BITOR_ASSIGN
                            case "|>" => TokenKind.PIPELINE
                            case "||" => TokenKind.OR
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'~' where word == "~>" => TokenKind.COMPOSITION
                    case _ => TokenKind.IDENTIFIER
                }
            case 3 =>
                match (word[0]) {
                    case b'!' where word == "!in" => TokenKind.NOT_IN
                    case b'&' where word == "&&=" => TokenKind.AND_ASSIGN
                    case b'*' where word == "**=" => TokenKind.EXP_ASSIGN
                    case b'.' =>
                        match (word) {
                            case "..." => TokenKind.ELLIPSIS
                            case "..=" => TokenKind.CLOSEDRANGEOP
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'<' where word == "<<=" => TokenKind.LSHIFT_ASSIGN
                    case b'>' where word == ">>=" => TokenKind.RSHIFT_ASSIGN
                    case b'f' where word == "for" => TokenKind.FOR
                    case b'l' where word == "let" => TokenKind.LET
                    case b'm' where word == "mut" => TokenKind.MUT
                    case b't' where word == "try" => TokenKind.TRY
                    case b'v' where word == "var" => TokenKind.VAR
                    case b'|' where word == "||=" => TokenKind.OR_ASSIGN
                    case _ => TokenKind.IDENTIFIER
                }
            case 4 =>
                match (word[0]) {
                    case b'B' where word == "Bool" => TokenKind.BOOLEAN
                    case b'I' where word == "Int8" => TokenKind.INT8
                    case b'R' where word == "Rune" => TokenKind.RUNE
                    case b'T' where word == "This" => TokenKind.THISTYPE
                    case b'U' where word == "Unit" => TokenKind.UNIT
                    case b'c' where word == "case" => TokenKind.CASE
                    case b'e' =>
                        match (word) {
                            case "else" => TokenKind.ELSE
                            case "enum" => TokenKind.ENUM
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'f' where word == "func" => TokenKind.FUNC
                    case b'i' where word == "init" => TokenKind.INIT
                    case b'm' where word == "main" => TokenKind.MAIN
                    case b'o' where word == "open" => TokenKind.OPEN
                    case b'p' where word == "prop" => TokenKind.PROP
                    case b't' =>
                        match (word) {
                            case "this" => TokenKind.THIS
                            case "true" => TokenKind.BOOL_LITERAL
                            case "type" => TokenKind.TYPE
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'w' where word == "with" => TokenKind.WITH
                    case _ => TokenKind.IDENTIFIER
                }
            case 5 =>
                match (word[0]) {
                    case b'I' =>
                        match (word) {
                            case "Int16" => TokenKind.INT16
                            case "Int32" => TokenKind.INT32
                            case "Int64" => TokenKind.INT64
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'U' where word == "UInt8" => TokenKind.UINT8
                    case b'b' where word == "break" => TokenKind.BREAK
                    case b'c' =>
                        match (word) {
                            case "catch" => TokenKind.CATCH
                            case "class" => TokenKind.CLASS
                            case "const" => TokenKind.CONST
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'f' where word == "false" => TokenKind.BOOL_LITERAL
                    case b'i' where word == "inout" => TokenKind.INOUT
                    case b'm' =>
                        match (word) {
                            case "macro" => TokenKind.MACRO
                            case "match" => TokenKind.MATCH
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'q' where word == "quote" => TokenKind.QUOTE
                    case b'r' where word == "redef" => TokenKind.REDEF
                    case b's' =>
                        match (word) {
                            case "spawn" => TokenKind.SPAWN
                            case "super" => TokenKind.SUPER
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b't' where word == "throw" => TokenKind.THROW
                    case b'w' =>
                        match (word) {
                            case "where" => TokenKind.WHERE
                            case "while" => TokenKind.WHILE
                            case _ => TokenKind.IDENTIFIER
                        }
                    case _ => TokenKind.IDENTIFIER
                }
            case 6 =>
                match (word[0]) {
                    case b'U' =>
                        match (word) {
                            case "UInt16" => TokenKind.UINT16
                            case "UInt32" => TokenKind.UINT32
                            case "UInt64" => TokenKind.UINT64
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'V' where word == "VArray" => TokenKind.VARRAY
                    case b'c' where word == "common" => TokenKind.COMMON
                    case b'e' where word == "extend" => TokenKind.EXTEND
                    case b'h' where word == "handle" =>
                        if (ehEnabled) { TokenKind.HANDLE } else { TokenKind.IDENTIFIER }
                    case b'i' where word == "import" => TokenKind.IMPORT
                    case b'p' where word == "public" => TokenKind.PUBLIC
                    case b'r' =>
                        match (word) {
                            case "resume" => if (ehEnabled) { TokenKind.RESUME } else { TokenKind.IDENTIFIER }
                            case "return" => TokenKind.RETURN
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b's' =>
                        match (word) {
                            case "sealed" => TokenKind.SEALED
                            case "static" => TokenKind.STATIC
                            case "struct" => TokenKind.STRUCT
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'u' where word == "unsafe" => TokenKind.UNSAFE
                    case _ => TokenKind.IDENTIFIER
                }
            case 7 =>
                match (word[0]) {
                    case b'F' =>
                        match (word) {
                            case "Float16" => TokenKind.FLOAT16
                            case "Float32" => TokenKind.FLOAT32
                            case "Float64" => TokenKind.FLOAT64
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'N' where word == "Nothing" => TokenKind.NOTHING
                    case b'f' =>
                        match (word) {
                            case "finally" => TokenKind.FINALLY
                            case "foreign" => TokenKind.FOREIGN
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b'p' =>
                        match (word) {
                            case "package" => TokenKind.PACKAGE
                            case "perform" => if (ehEnabled) { TokenKind.PERFORM } else { TokenKind.IDENTIFIER }
                            case "private" => TokenKind.PRIVATE
                            case _ => TokenKind.IDENTIFIER
                        }
                    case _ => TokenKind.IDENTIFIER
                }
            case 8 =>
                match (word[0]) {
                    case b'a' where word == "abstract" => TokenKind.ABSTRACT
                    case b'c' where word == "continue" => TokenKind.CONTINUE
                    case b'f' where word == "features" => TokenKind.FEATURES
                    case b'i' where word == "internal" => TokenKind.INTERNAL
                    case b'o' =>
                        match (word) {
                            case "operator" => TokenKind.OPERATOR
                            case "override" => TokenKind.OVERRIDE
                            case _ => TokenKind.IDENTIFIER
                        }
                    case b's' where word == "specific" => TokenKind.SPECIFIC
                    case b't' where word == "throwing" =>
                        if (ehEnabled) { TokenKind.THROWING } else { TokenKind.IDENTIFIER }
                    case _ => TokenKind.IDENTIFIER
                }
            case 9 =>
                match (word[0]) {
                    case b'I' where word == "IntNative" => TokenKind.INTNATIVE
                    case b'i' where word == "interface" => TokenKind.INTERFACE
                    case b'p' where word == "protected" => TokenKind.PROTECTED
                    case _ => TokenKind.IDENTIFIER
                }
            case 10 =>
                match (word[0]) {
                    case b'U' where word == "UIntNative" => TokenKind.UINTNATIVE
                    case _ => TokenKind.IDENTIFIER
                }
            case 12 =>
                match (word[0]) {
                    case b's' where word == "synchronized" => TokenKind.SYNCHRONIZED
                    case _ => TokenKind.IDENTIFIER
                }
            case _ => TokenKind.IDENTIFIER
        }
    }
}
