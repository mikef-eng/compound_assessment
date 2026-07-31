// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice ERC20 whose `transferFrom` attempts a single armed re-entrant call into a target
///         contract before completing, simulating a token with transfer hooks (e.g. ERC777-style
///         callbacks). Used to prove the market's reentrancy guard actually blocks a same-
///         transaction re-entrant call into another guarded function (see VULN-07).
contract ReentrantERC20 {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    address internal _reentrancyTarget;
    bytes internal _reentrancyCalldata;
    bool internal _reentrancyArmed;

    event Transfer(address indexed from, address indexed to, uint256 amount);
    event Approval(address indexed owner, address indexed spender, uint256 amount);

    constructor(string memory name_, string memory symbol_) {
        name = name_;
        symbol = symbol_;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    /// @notice Arms a single re-entrant call into `target` with `data`, fired on the next
    ///         `transferFrom`.
    function armReentrancy(address target, bytes calldata data) external {
        _reentrancyTarget = target;
        _reentrancyCalldata = data;
        _reentrancyArmed = true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        return _transfer(msg.sender, to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= amount, "insufficient allowance");
            allowance[from][msg.sender] = allowed - amount;
        }
        _maybeReenter();
        return _transfer(from, to, amount);
    }

    function _maybeReenter() internal {
        if (!_reentrancyArmed) return;
        _reentrancyArmed = false;

        (bool ok, bytes memory ret) = _reentrancyTarget.call(_reentrancyCalldata);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    function _transfer(address from, address to, uint256 amount) internal returns (bool) {
        require(balanceOf[from] >= amount, "insufficient balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }
}
