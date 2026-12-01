package cjcj::parse

import std.collection.*

extend ParserImpl {
    public func ParseTopLvlFeatures(annos: ArrayList<Annotation>): FeaturesDirective {
        let directive = FeaturesDirective()
        let token = ExpectView(TokenKind.FEATURES, "expected 'features'")
        directive.featuresPos = token.Begin()
        directive.begin = token.Begin()
        directive.end = token.End()
        for (anno in annos) {
            if (anno.kind != AnnotationKind.NON_PRODUCT) {
                DiagUnexpectedAnnoOn(anno, directive.featuresPos, anno.identifier.Val(), "features")
                directive.isBroken = true
            }
            directive.annotations.add(anno)
        }
        if (!directive.annotations.isEmpty()) {
            directive.begin = directive.annotations[0].begin
        }
        ParseFeatureDirective(directive)
        if (let Some(set) <- directive.featuresSet) {
            directive.end = set.end
        }
        SkipNLOrSemi()
        return directive
    }

    public func ParseFeatureDirective(features: FeaturesDirective): Unit {
        let set = FeaturesSet()
        features.featuresSet = set
        var isBroken = false
        if (!Skip(TokenKind.LCURL)) {
            DiagExpectCharacter(lastView.End(), "{")
            isBroken = true
        } else {
            set.lCurlPos = lastView.Begin()
            set.begin = lastView.Begin()
        }
        ParseFeaturesSet(set)
        if (!Skip(TokenKind.RCURL)) {
            if (!set.lCurlPos.IsZero()) {
                DiagExpectedRightDelimiter("{", set.lCurlPos)
            } else {
                DiagExpectCharacter(lastView.End(), "}")
            }
            isBroken = true
        } else {
            set.rCurlPos = lastView.Begin()
            set.end = lastView.End()
        }
        if (isBroken) {
            features.isBroken = true
            set.isBroken = true
        }
    }

    public func ParseFeaturesSet(features: FeaturesSet): Unit {
        var isBroken = false
        while (!Seeing(TokenKind.END)) {
            if (Seeing(TokenKind.RCURL) || isBroken) {
                break
            }
            if (Seeing(TokenKind.IDENTIFIER)) {
                if (lastView.kind == TokenKind.IDENTIFIER) {
                    DiagExpectCharacter(lastView.End(), "'.' or ','")
                    ConsumeUntilAny([TokenKind.NL, TokenKind.COMMA, TokenKind.RCURL], targetTokenConsumed: false)
                    isBroken = true
                } else {
                    ParseFeatureId(features)
                }
                if (Skip(TokenKind.COMMA)) {
                    features.commaPoses.add(lastView.Begin())
                }
            } else {
                DiagExpectedIdentifier(MakeRange(lastView.Begin(), lastView.End()), "an identifier", "after this", false)
                ConsumeUntilAny([TokenKind.NL, TokenKind.COMMA, TokenKind.RCURL], targetTokenConsumed: false)
                isBroken = true
            }
        }
        features.end = lastView.End()
        if (isBroken) {
            features.isBroken = true
        }
    }

    public func ParseFeatureId(features: FeaturesSet): Unit {
        let content = FeatureId()
        var first = true
        var isBroken = false
        while (Skip(TokenKind.IDENTIFIER) || Skip(TokenKind.DOT)) {
            let token = lastView
            if (first) {
                content.begin = token.Begin()
                content.end = token.End()
                first = false
            }
            if (token.kind == TokenKind.IDENTIFIER) {
                let identifier = ParseIdentifierFromToken(token)
                content.identifiers.add(identifier)
                if (identifier.IsRaw()) {
                    DiagRawIdentifierNotAllowed(token.Value())
                    isBroken = true
                }
            } else {
                content.dotPoses.add(token.Begin())
            }
            content.end = token.End()
            if (Seeing(token.kind)) {
                isBroken = true
            }
            if (isBroken) {
                break
            }
        }
        if (lastView.kind != TokenKind.IDENTIFIER) {
            DiagExpectedIdentifier(MakeRange(content.begin, content.end), "an identifier", "after this", false)
            isBroken = true
        }
        if (isBroken) {
            content.isBroken = true
        }
        if (!content.identifiers.isEmpty()) {
            features.content.add(content)
        }
    }
}
