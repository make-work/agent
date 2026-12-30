#!/usr/bin/env python3
"""The names packaging, smoke tests and tooling need for each compiled product.

`MCPFilesystemIdentity` owns these names in Swift. `test_minibrain_identity.py` keeps both in step.
Selecting a product here only chooses what to build or expect. It never authorizes signing.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import os
import shlex

REPOPROMPT_CE = 'repoprompt-ce'
MINIBRAIN_AGENT = 'minibrain-agent'


@dataclass(frozen=True)
class Identity:
    display_name: str
    executable: str
    bundle_id: str
    url_name: str
    url_scheme: str
    document_type: str
    command: str
    client_name: str
    support_directory: str
    state_directory: str
    socket_directory: str
    socket_stem: str
    socket_record: str
    # Relative to Application Support, outside the state directory of any product.
    debug_app: str
    # Extra compiler condition. RepoPrompt CE needs none.
    swift_condition: str = ''
    # Optional product-specific .icns override relative to repo root. RepoPrompt CE uses default AppResources/AppBundle icons.
    icon_source: str = ''
    helper: str = 'repoprompt-mcp'


IDENTITIES = {
    (REPOPROMPT_CE, 'release'): Identity(
        'RepoPrompt CE', 'RepoPrompt', 'com.repoprompt.ce', 'com.pvncher.repoprompt.ce', 'repoprompt-ce',
        'com.pvncher.repoprompt.ce.document', 'rpce-cli', 'RepoPrompt CLI', 'RepoPrompt CE', 'RepoPrompt CE',
        'repoprompt-ce-mcp', 'repoprompt-ce', 'repoprompt-ce-socket-identity-v1', 'RepoPrompt CE/DebugApps/RepoPrompt.app'),
    (REPOPROMPT_CE, 'debug'): Identity(
        'RepoPrompt CE Debug', 'RepoPromptDebug', 'com.repoprompt.ce.debug', 'com.pvncher.repoprompt.ce', 'repoprompt-ce',
        'com.pvncher.repoprompt.ce.document', 'rpce-cli-debug', 'RepoPrompt CLI', 'RepoPrompt CE', 'RepoPrompt CE Debug',
        'repoprompt-ce-mcp', 'repoprompt-ce-D', 'repoprompt-ce-socket-identity-v1', 'RepoPrompt CE/DebugApps/RepoPrompt.app'),
    (MINIBRAIN_AGENT, 'release'): Identity(
        'minibrain Agent', 'MinibrainAgent', 'dev.minibrain.agent', 'dev.minibrain.agent', 'minibrain-agent',
        'dev.minibrain.agent.document', 'minibrain-agent', 'Minibrain Agent CLI', 'Minibrain Agent', 'Minibrain Agent',
        'minibrain-agent-mcp', 'minibrain-agent', 'minibrain-agent-socket-identity-v1',
        'Minibrain Agent Debug Apps/Minibrain Agent Debug.app', 'MINIBRAIN_AGENT',
        'AppBundle/AppIconMinibrainAgent.icns', 'minibrain-agent-mcp'),
    (MINIBRAIN_AGENT, 'debug'): Identity(
        'minibrain Agent Debug', 'MinibrainAgentDebug', 'dev.minibrain.agent.debug', 'dev.minibrain.agent.debug', 'minibrain-agent-debug',
        'dev.minibrain.agent.debug.document', 'minibrain-agent-debug', 'Minibrain Agent Debug CLI', 'Minibrain Agent Debug', 'Minibrain Agent Debug',
        'minibrain-agent-mcp-d', 'minibrain-agent-D', 'minibrain-agent-debug-socket-identity-v1',
        'Minibrain Agent Debug Apps/Minibrain Agent Debug.app', 'MINIBRAIN_AGENT',
        'AppBundle/AppIconMinibrainAgentDebug.icns', 'minibrain-agent-mcp'),
}
PRODUCTS = tuple(dict.fromkeys(product for product, _ in IDENTITIES))


def helper_for_executable(executable):
    for identity in IDENTITIES.values():
        if identity.executable == executable:
            return identity.helper
    # Older CE packages may use a different app executable.
    return IDENTITIES[REPOPROMPT_CE, 'release'].helper


def helper_links(contents, helper):
    """Exact relative links accepted in a staged or signed bundle."""
    legacy = IDENTITIES[REPOPROMPT_CE, 'release'].helper
    links = {
        contents / 'Resources' / legacy: f'../MacOS/{helper}',
        contents / 'Resources/bin' / legacy: f'../../MacOS/{helper}',
    }
    if helper != legacy:
        links[contents / 'MacOS' / legacy] = helper
    return links


def selected():
    """The product this build was asked for. Only an absent selector means RepoPrompt CE."""
    product = os.environ.get('MAKEWORK_PRODUCT', REPOPROMPT_CE)
    if product not in PRODUCTS:
        raise SystemExit(f'ERROR: MAKEWORK_PRODUCT must be one of {", ".join(PRODUCTS)}, got {product!r}')
    return product


def main():
    parser = argparse.ArgumentParser(description='Print one product identity as shell assignments.')
    parser.add_argument('configuration', choices=('release', 'debug'))
    parser.add_argument('--product', choices=PRODUCTS, help='defaults to MAKEWORK_PRODUCT')
    arguments = parser.parse_args()
    product = arguments.product or selected()
    print(f'IDENTITY_PRODUCT={shlex.quote(product)}')
    for name, value in vars(IDENTITIES[product, arguments.configuration]).items():
        print(f'IDENTITY_{name.upper()}={shlex.quote(value)}')


if __name__ == '__main__':
    main()
