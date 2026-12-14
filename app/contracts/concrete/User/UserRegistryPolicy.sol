import "./UserRegistry.sol";

/**
 * Logic contract for the UserRegistry proxy at 0x720, installed with
 * setLogicContract. Cirrus names a user's tables after the username, so a
 * username must be non-empty, use only A-Z, a-z, 0-9 and '_', and must not
 * start with "BlockApps", the namespace of the platform's own tables.
 */
contract UserRegistryPolicy {
    function canCreateUser(string _username, address _initialOwner) public returns (bool) {
        bytes chars = bytes(_username);
        bytes reserved = bytes("BlockApps");
        if (chars.length == 0) {
            return false;
        }
        bool startsReserved = chars.length >= reserved.length;
        for (uint i = 0; i < chars.length; i++) {
            if (!((chars[i] >= 0x41 && chars[i] <= 0x5a) ||
                  (chars[i] >= 0x61 && chars[i] <= 0x7a) ||
                  (chars[i] >= 0x30 && chars[i] <= 0x39) ||
                  chars[i] == 0x5f)) {
                return false;
            }
            if (i < reserved.length && chars[i] != reserved[i]) {
                startsReserved = false;
            }
        }
        return !startsReserved;
    }

    // Once a logic contract is set, the registry hands each new User to its
    // owner through this; it does what the registry does without one.
    function initializeUser(string _username, address _initialOwner, address _newUser) public {
        User(_newUser).transferOwnership(_initialOwner);
    }
}
