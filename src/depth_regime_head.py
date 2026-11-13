"""Classifier head for the depth-regime checkpoint (shared by V6 evidence and legacy V5)."""
import torch
import torch.nn as nn


class DepthRegimeHead(nn.Module):
    def __init__(self, input_dim: int, class_count: int):
        super().__init__()
        self.net = nn.Sequential(
            nn.LayerNorm(input_dim),
            nn.Dropout(0.15),
            nn.Linear(input_dim, 128),
            nn.ReLU(),
            nn.Dropout(0.15),
            nn.Linear(128, class_count),
        )

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return self.net(x)
