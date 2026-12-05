import Foundation

/// Generated two-copper-layer profile, using the corpus's ordered stack and legacy layer sections.
func libraryCreationPcbSettings() throws -> Data {
    var text = "|FILENAME=|KIND=Protel_Advanced_PCB_Library|VERSION=3.00|DATE=|TIME="
    func put(_ key: String, _ value: String) { text += "|\(key)=\(value)" }
    func section() { text += "\r|RECORD=Board" }
    func guid() -> String { "{\(UUID().uuidString)}" }
    let stack: [(String, UInt32)] = [("Top Paste",16973832),("Top Overlay",16973830),("Top Solder",16973834),
        ("Top Layer",16777217),("Dielectric 1",17039361),("Bottom Layer",16842751),
        ("Bottom Solder",16973835),("Bottom Overlay",16973831),("Bottom Paste",16973833)]
    let stackIDs = stack.map { _ in guid() }
    let masterID = guid()
    put("V9_MASTERSTACK_STYLE","0"); put("V9_MASTERSTACK_ID",masterID); put("V9_MASTERSTACK_NAME","Master layer stack")
    put("V9_MASTERSTACK_SHOWTOPDIELECTRIC","FALSE"); put("V9_MASTERSTACK_SHOWBOTTOMDIELECTRIC","FALSE"); put("V9_MASTERSTACK_ISFLEX","FALSE")
    func layer(_ prefix: String, _ name: String, _ id: UInt32, _ identity: String) {
        put(prefix+"ID",identity); put(prefix+"NAME",name); put(prefix+"LAYERID",String(id)); put(prefix+"USEDBYPRIMS","FALSE")
        if id == 16777217 || id == 16842751 || id >= 16777218 && id <= 16777247 {
            put(prefix+"COPTHICK","1.4mil"); put(prefix+"COMPONENTPLACEMENT",id == 16777217 ? "1" : id == 16842751 ? "2" : "0")
        } else if id == 17039361 || id == 16973834 || id == 16973835 {
            let solder = id != 17039361
            put(prefix+"DIELTYPE",solder ? "3" : "0"); put(prefix+"DIELCONST",solder ? "3.500" : "4.800")
            put(prefix+"DIELHEIGHT",solder ? "0.4mil" : "12.6mil"); put(prefix+"DIELMATERIAL",solder ? "Solder Resist" : "FR-4")
            if solder { put(prefix+"COVERLAY_EXPANSION","0mil") }
        } else if id >= 16842753 && id <= 16842768 {
            put(prefix+"COPTHICK","1.4mil"); put(prefix+"PULLBACKDISTANCE","20mil")
        } else if id >= 16908289 && id <= 16908320 { put(prefix+"MECHENABLED",id == 16908289 ? "TRUE" : "FALSE") }
    }
    for (i,value) in stack.enumerated() { layer("V9_STACK_LAYER\(i)_",value.0,value.1,stackIDs[i]) }
    var cache: [(String,UInt32)] = [("Multi-Layer",16973839),("Connections",16973840),("Background",16973841),
        ("DRC Error Markers",16973842),("DRC Detail Markers",16973850),("Selections",16973843),
        ("Visible Grid 1",16973844),("Visible Grid 2",16973845),("Pad Holes",16973846),("Via Holes",16973847),
        ("Top Pad Master",16973848),("Bottom Pad Master",16973849)] + stack
    cache += (1...30).map { ("Mid-Layer \($0)",16777217+UInt32($0)) }
    cache += (1...16).map { ("Internal Plane \($0)",16842752+UInt32($0)) }
    cache += [("Drill Guide",16973836),("Keep-Out Layer",16973837)]
    cache += (1...16).map { ("Mechanical \($0)",16908288+UInt32($0)) }
    cache += [("Drill Drawing",16973838)]
    cache += (17...32).map { ("Mechanical \($0)",16908288+UInt32($0)) }
    var identities: [UInt32:String] = [:]
    for (i,value) in cache.enumerated() {
        let identity = stack.firstIndex(where: { $0.1 == value.1 }).map { stackIDs[$0] } ?? guid()
        identities[value.1] = identity
        layer("V9_CACHE_LAYER\(i)_",value.0,value.1,identity)
    }
    put("LAYERMASTERSTACK_V8STYLE","0"); put("LAYERMASTERSTACK_V8ID",masterID); put("LAYERMASTERSTACK_V8NAME","Master layer stack")
    put("LAYERMASTERSTACK_V8SHOWTOPDIELECTRIC","FALSE"); put("LAYERMASTERSTACK_V8SHOWBOTTOMDIELECTRIC","FALSE"); put("LAYERMASTERSTACK_V8ISFLEX","FALSE")
    let legacyStack = stack + [("Drill Guide",UInt32(16973836)),("Keep-Out Layer",UInt32(16973837))]
        + (1...16).map { ("Mechanical \($0)",16908288+UInt32($0)) }
        + [("Drill Drawing",16973838)] + Array(cache[0..<4]) + Array(cache[5..<12]) + [cache[4]]
        + (17...32).map { ("Mechanical \($0)",16908288+UInt32($0)) }
    for (i,value) in legacyStack.enumerated() { layer("LAYER_V8_\(i)",value.0,value.1,identities[value.1]!) }
    for side in ["TOP","BOTTOM"] {
        put(side+"TYPE","3"); put(side+"CONST","3.500"); put(side+"HEIGHT","0.4mil"); put(side+"MATERIAL","Solder Resist")
    }
    put("LAYERSTACKSTYLE","0")
    put("SHOWTOPDIELECTRIC","FALSE"); put("SHOWBOTTOMDIELECTRIC","FALSE")
    let names = ["Top Layer"] + (1...30).map { "Mid-Layer \($0)" } + ["Bottom Layer","Top Overlay","Bottom Overlay","Top Paste","Bottom Paste","Top Solder","Bottom Solder"]
        + (1...16).map { "Internal Plane \($0)" } + ["Drill Guide","Keep-Out Layer"]
        + (1...16).map { "Mechanical \($0)" } + ["Drill Drawing","Multi-Layer","Connections","Background","DRC Error Markers","Selections","Visible Grid 1","Visible Grid 2","Pad Holes","Via Holes"]
    func legacy(_ prefix: String, _ name: String, _ previous: Int, _ next: Int, _ mechanical: Bool) {
        put(prefix+"NAME",name); put(prefix+"PREV",String(previous)); put(prefix+"NEXT",String(next)); put(prefix+"MECHENABLED",mechanical ? "TRUE" : "FALSE")
        put(prefix+"COPTHICK","1.4mil"); put(prefix+"DIELTYPE","0"); put(prefix+"DIELCONST","4.800"); put(prefix+"DIELHEIGHT","12.6mil"); put(prefix+"DIELMATERIAL","FR-4")
    }
    for (index,name) in names.enumerated() {
        let i = index+1
        if i > 1 && i % 5 == 1 { section() }
        legacy("LAYER\(i)",name,i == 32 ? 1 : [34,36,38].contains(i) ? 32 : 0,
               i == 1 ? 32 : [33,35,37].contains(i) ? 1 : 0,i == 57)
    }
    for i in 0..<16 {
        put("LAYERV7_\(i)LAYERID",String(16908305+i)); legacy("LAYERV7_\(i)","Mechanical \(i+17)",16973824,16973824,false)
    }
    section()
    put("BIGVISIBLEGRIDSIZE","0.000"); put("VISIBLEGRIDSIZE","0.000")
    for key in ["SNAPGRIDSIZE","SNAPGRIDSIZEX","SNAPGRIDSIZEY"] { put(key,"100000.000000") }
    put("ELECTRICALGRIDRANGE","8mil"); put("ELECTRICALGRIDENABLED","TRUE"); put("DOTGRID","TRUE"); put("DOTGRIDLARGE","TRUE"); put("DISPLAYUNIT","0")
    put("SHOWDEFAULTSETS","TRUE"); put("LAYERSETSCOUNT","0")
    section(); put("CFGALL.CONFIGURATIONKIND","1"); put("CFG2D.CURRENTLAYER","TOP"); put("VISIBLEGRIDMULTFACTOR","1.000"); put("BIGVISIBLEGRIDMULTFACTOR","5.000")
    section(); put("CURRENT2D3DVIEWSTATE","2D")
    section(); for (key,value) in [("VP.LX","490000000"),("VP.HX","510000000"),("VP.LY","490000000"),("VP.HY","510000000")] { put(key,value) }
    section(); put("2DCONFIGTYPE",".config_2dsimple"); put("2DCONFIGURATION","`RECORD=Board`CFGALL.CONFIGURATIONKIND=1`CFG2D.CURRENTLAYER=TOP")
    section(); put("2DCONFIGFULLFILENAME","(Not Saved)")
    section(); put("3DCONFIGTYPE",".config_3d"); put("3DCONFIGURATION","`RECORD=Board`CFGALL.CONFIGURATIONKIND=3")
    section(); put("3DCONFIGFULLFILENAME","(Not Saved)")
    section(); put("LOOKAT.X","500000000.000000"); put("LOOKAT.Y","500000000.000000"); put("LOOKAT.Z","0.000000")
    put("EGRANGE","8mil"); put("EGENABLED","TRUE"); put("GRIDSNAPENABLED","TRUE"); put("BOARDVERSION","5.01")
    for key in ["VAULTGUID","FOLDERGUID","LIFECYCLEDEFINITIONGUID","REVISIONNAMINGSCHEMEGUID"] { put(key,"") }
    // ponytail: view preferences use a minimal generated profile; Altium reopen acceptance remains an owner check.
    return try libraryBlock(Data((text+"\0").utf8))
}
