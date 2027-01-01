import Foundation

/// Plain names for the ICAO type codes seen most over the United States. The feed sends the code only ("C172").
///
/// Not a full register: a code that is missing here is shown as the code, which is what a controller's strip has.
/// One code often covers several models, so the name is the family's, never a guess at the variant.
enum AircraftTypeNames {

    static func name(_ code: String) -> String? { table[code.uppercased()] }

    static let table: [String: String] = [
        // Cessna, piston and Caravan
        "C120": "Cessna 120", "C140": "Cessna 140", "C150": "Cessna 150", "C152": "Cessna 152",
        "C170": "Cessna 170", "C172": "Cessna 172 Skyhawk", "C72R": "Cessna 172RG Cutlass", "C175": "Cessna 175 Skylark",
        "C177": "Cessna 177 Cardinal", "C77R": "Cessna 177RG Cardinal", "C180": "Cessna 180 Skywagon",
        "C182": "Cessna 182 Skylane", "C82R": "Cessna R182 Skylane RG", "C82S": "Cessna T182 Turbo Skylane",
        "C82T": "Cessna TR182 Turbo Skylane RG", "C185": "Cessna 185 Skywagon", "C188": "Cessna 188 AgTruck",
        "C195": "Cessna 195", "C206": "Cessna 206 Stationair", "T206": "Cessna T206 Turbo Stationair",
        "C208": "Cessna 208 Caravan", "C210": "Cessna 210 Centurion", "T210": "Cessna T210 Turbo Centurion",
        "P210": "Cessna P210 Centurion", "C310": "Cessna 310", "C337": "Cessna 337 Skymaster",
        "P337": "Cessna P337 Skymaster", "C340": "Cessna 340", "C402": "Cessna 402", "C414": "Cessna 414 Chancellor",
        "C421": "Cessna 421 Golden Eagle", "COL4": "Cessna 400 Corvalis TT", "O1": "Cessna O-1 Bird Dog",
        // Cessna Citation
        "C510": "Cessna Citation Mustang", "C525": "Cessna CitationJet", "C25A": "Cessna Citation CJ2",
        "C25B": "Cessna Citation CJ3", "C25C": "Cessna Citation CJ4", "C550": "Cessna Citation II",
        "C560": "Cessna Citation V", "C56X": "Cessna Citation Excel", "C680": "Cessna Citation Sovereign",
        "C68A": "Cessna Citation Latitude", "C700": "Cessna Citation Longitude", "C750": "Cessna Citation X",
        // Piper
        "J3": "Piper J-3 Cub", "J5": "Piper J-5 Cub Cruiser", "PA11": "Piper PA-11 Cub Special",
        "PA12": "Piper PA-12 Super Cruiser", "PA16": "Piper PA-16 Clipper", "PA18": "Piper PA-18 Super Cub",
        "PA20": "Piper PA-20 Pacer", "PA22": "Piper PA-22 Tri-Pacer", "PA23": "Piper PA-23 Apache",
        "PA24": "Piper PA-24 Comanche", "PA25": "Piper PA-25 Pawnee", "P28A": "Piper PA-28 Cherokee",
        "P28B": "Piper PA-28 Dakota", "P28R": "Piper PA-28R Arrow", "PA30": "Piper PA-30 Twin Comanche",
        "PA31": "Piper PA-31 Navajo", "PA32": "Piper PA-32 Cherokee Six", "P32R": "Piper PA-32R Lance or Saratoga",
        "PA34": "Piper PA-34 Seneca", "PA38": "Piper PA-38 Tomahawk", "PA44": "Piper PA-44 Seminole",
        "PA46": "Piper PA-46 Malibu", "P46T": "Piper PA-46 Meridian",
        // Beechcraft
        "BE18": "Beech 18", "BE20": "Beech King Air 200", "BE23": "Beech 23 Musketeer", "BE24": "Beech 24 Sierra",
        "BE30": "Beech King Air 300", "BE33": "Beech 33 Bonanza", "BE35": "Beech 35 Bonanza", "BE36": "Beech 36 Bonanza",
        "BT36": "Beech B36TC Bonanza", "BE40": "Beechjet 400", "BE55": "Beech 55 Baron", "BE58": "Beech 58 Baron",
        "BE60": "Beech 60 Duke", "BE95": "Beech 95 Travel Air", "BE9L": "Beech King Air 90", "B350": "Beech King Air 350",
        "T34P": "Beech T-34 Mentor", "H25B": "Hawker 800",
        // Other general aviation
        "AA1": "American AA-1", "AA5": "American AA-5 Tiger", "AC11": "Rockwell Commander 112", "AEST": "Aerostar 600",
        "BL17": "Bellanca 17 Viking", "BL8": "Bellanca 8 Decathlon", "CH7A": "Bellanca 7 Champion",
        "CH7B": "Bellanca 7 Citabria", "CC11": "CubCrafters Carbon Cub", "DA40": "Diamond DA40", "DA42": "Diamond DA42",
        "DA62": "Diamond DA62", "DV20": "Diamond DA20", "DHC2": "de Havilland DHC-2 Beaver", "E300": "Extra EA-300",
        "ERCO": "Ercoupe", "FDCT": "Flight Design CT", "GLAS": "Glasair", "GLST": "GlaStar", "HUSK": "Aviat Husky",
        "K100": "Kodiak 100", "L8": "Luscombe 8", "LA4": "Lake LA-4", "LGEZ": "Rutan Long-EZ", "LNC2": "Lancair 320",
        "M20P": "Mooney M20", "M20T": "Mooney M20 Turbo", "M5": "Maule M-5", "M7": "Maule M-7",
        "NAVI": "North American Navion", "PC12": "Pilatus PC-12", "PTS1": "Pitts S-1", "PTS2": "Pitts S-2",
        "RV4": "Van's RV-4", "RV6": "Van's RV-6", "RV7": "Van's RV-7", "RV8": "Van's RV-8", "RV9": "Van's RV-9",
        "RV10": "Van's RV-10", "RV12": "Van's RV-12", "RV14": "Van's RV-14", "S108": "Stinson 108",
        "SR20": "Cirrus SR20", "SR22": "Cirrus SR22", "S22T": "Cirrus SR22T", "ST75": "Boeing Stearman",
        "T6": "North American T-6 Texan", "P51": "North American P-51 Mustang", "TAYB": "Taylorcraft B",
        "TBM7": "Socata TBM 700", "TBM8": "Socata TBM 850", "TBM9": "Daher TBM 900",
        "AT5T": "Air Tractor AT-502", "AT6T": "Air Tractor AT-602", "AT8T": "Air Tractor AT-802",
        "G164": "Grumman Ag-Cat",
        // Business jets
        "CL30": "Bombardier Challenger 300", "CL35": "Bombardier Challenger 350", "CL60": "Bombardier Challenger 600",
        "GLEX": "Bombardier Global Express", "GL5T": "Bombardier Global 5000", "GL7T": "Bombardier Global 7500",
        "E50P": "Embraer Phenom 100", "E55P": "Embraer Phenom 300", "E545": "Embraer Legacy 450 or Praetor 500",
        "E550": "Embraer Legacy 500 or Praetor 600", "EA50": "Eclipse 500", "F2TH": "Dassault Falcon 2000",
        "F900": "Dassault Falcon 900", "FA50": "Dassault Falcon 50", "FA7X": "Dassault Falcon 7X",
        "FA8X": "Dassault Falcon 8X", "G280": "Gulfstream G280", "GLF4": "Gulfstream IV", "GLF5": "Gulfstream V",
        "GLF6": "Gulfstream G650", "GA5C": "Gulfstream G500", "HDJT": "HondaJet", "LJ35": "Learjet 35",
        "LJ45": "Learjet 45", "LJ60": "Learjet 60", "PC24": "Pilatus PC-24", "SF50": "Cirrus Vision Jet",
        // Airliners and freighters
        "A19N": "Airbus A319neo", "A20N": "Airbus A320neo", "A21N": "Airbus A321neo", "A306": "Airbus A300-600",
        "A319": "Airbus A319", "A320": "Airbus A320", "A321": "Airbus A321", "A332": "Airbus A330-200",
        "A333": "Airbus A330-300", "A339": "Airbus A330-900", "A359": "Airbus A350-900", "A35K": "Airbus A350-1000",
        "A388": "Airbus A380-800", "BCS1": "Airbus A220-100", "BCS3": "Airbus A220-300",
        "B712": "Boeing 717-200", "B737": "Boeing 737-700", "B738": "Boeing 737-800", "B739": "Boeing 737-900",
        "B37M": "Boeing 737 MAX 7", "B38M": "Boeing 737 MAX 8", "B39M": "Boeing 737 MAX 9",
        "B744": "Boeing 747-400", "B748": "Boeing 747-8", "B752": "Boeing 757-200", "B753": "Boeing 757-300",
        "B762": "Boeing 767-200", "B763": "Boeing 767-300", "B764": "Boeing 767-400", "B772": "Boeing 777-200",
        "B77L": "Boeing 777-200LR", "B77W": "Boeing 777-300ER", "B788": "Boeing 787-8", "B789": "Boeing 787-9",
        "B78X": "Boeing 787-10", "MD11": "McDonnell Douglas MD-11", "CRJ2": "Bombardier CRJ-200",
        "CRJ7": "Bombardier CRJ-700", "CRJ9": "Bombardier CRJ-900", "E145": "Embraer ERJ-145", "E170": "Embraer E170",
        "E75L": "Embraer E175", "E75S": "Embraer E175", "E190": "Embraer E190", "E290": "Embraer E190-E2",
        "E295": "Embraer E195-E2", "AT72": "ATR 72", "AT76": "ATR 72-600", "DH8D": "Dash 8-400",
        // Helicopters
        "A119": "Leonardo AW119 Koala", "A139": "Leonardo AW139", "AS50": "Airbus H125 AStar", "B06": "Bell 206 JetRanger",
        "B407": "Bell 407", "B429": "Bell 429", "B47G": "Bell 47", "UH1": "Bell UH-1 Huey", "EC30": "Airbus H130",
        "EC35": "Airbus H135", "EC45": "Airbus H145", "EN28": "Enstrom F-28", "H269": "Schweizer 269", "H500": "MD 500",
        "R22": "Robinson R22", "R44": "Robinson R44", "R66": "Robinson R66", "S76": "Sikorsky S-76",
        // Military
        "B52": "Boeing B-52 Stratofortress", "C130": "Lockheed C-130 Hercules", "C30J": "Lockheed C-130J Hercules",
        "C17": "Boeing C-17 Globemaster III", "F16": "Lockheed F-16", "F18S": "Boeing F/A-18 Super Hornet",
        "F35": "Lockheed F-35", "H60": "Sikorsky H-60 Black Hawk", "K35R": "Boeing KC-135 Stratotanker",
        "P8": "Boeing P-8 Poseidon", "T38": "Northrop T-38 Talon", "V22": "Bell-Boeing V-22 Osprey",
        // Not a model at all: ICAO's words for a kind of aircraft with no code of its own
        "BALL": "Balloon", "GLID": "Glider", "GYRO": "Gyroplane", "SHIP": "Airship", "ULAC": "Ultralight",
    ]
}
