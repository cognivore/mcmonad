import qualified Data.Map.Strict as Map
import MCMonad

main :: IO ()
main = mcmonad defaultConfig
    { mcKeys = \cfg -> Map.insert (modMask cfg, kQ) restart (defaultKeys cfg)
    , ocrIndex = False
    }
